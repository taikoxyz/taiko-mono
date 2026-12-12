import ZkGasModel

/-!
# Reviewable zk gas metering claims

The metering propositions describe how one block's zk gas charges are accounted: the block
limit, the abort of the transaction that exceeds it, the commit of one that fits and the block
total. Each transaction is the list of its charges in metering order, starting with its
intrinsic charge; how an opcode or precompile charge is computed is not part of these claims.
They range over every schedule, so they hold for `unzen` in particular.

The step propositions are about the step model `stepOutcome` (`ZkGasModel.Step`) on Unzen: the
branch list the coverage gate uses is complete, no step raises the frame's gas, and only a spawn
opcode opens a frame. The last one relates the 64-bit hosts' `stepOutcome` to the same step on a
32-bit build (`stepOutcomeOn`): they agree whenever the values the step hands to `usize` fit
32 bits.
-/
namespace TaikoSpec.ZkGas.Statements

/-- A block never uses more zk gas than its limit, whatever its transactions charge. -/
def BlockWithinLimit : Prop :=
  ∀ (s : Schedule) (txs : List (List Nat)), (meterBlock s txs).2 ≤ s.blockLimit

/-- Take a block whose transactions `pre` all committed, followed by a transaction `tx` whose
charges exceed what the block has left. Then `tx` aborts: it contributes nothing to the block
total, which stays `pre`'s, and the transactions `rest` after it are not executed, so they get
no result and change nothing. -/
def AbortContributesNothing : Prop :=
  ∀ (s : Schedule) (pre : List (List Nat)) (tx : List Nat) (rest : List (List Nat)),
    none ∉ (meterBlock s pre).1 →
    meterTx s (meterBlock s pre).2 tx = none →
    meterBlock s (pre ++ tx :: rest) = ((meterBlock s pre).1 ++ [none], (meterBlock s pre).2)

/-- Every committed transaction's total is the sum of its charges, intrinsic charge included,
and the block total is the sum of the committed transactions' totals. -/
def TotalIsSum : Prop :=
  ∀ (s : Schedule) (txs : List (List Nat)),
    (∀ (i n : Nat), (meterBlock s txs).1[i]? = some (some n) → txs[i]?.map List.sum = some n) ∧
      (meterBlock s txs).2 = ((meterBlock s txs).1.filterMap id).sum

/-- Take a block whose transactions `pre` all committed, followed by a transaction `tx` whose
charges fit what the block has left. Then `tx` commits with the sum of its charges, intrinsic
charge included, as its result, and adds that sum to the block total. With the claims above, this
rules out a meter that aborts transactions that fit. -/
def FitCommits : Prop :=
  ∀ (s : Schedule) (pre : List (List Nat)) (tx : List Nat) (rest : List (List Nat)),
    none ∉ (meterBlock s pre).1 →
    tx.sum ≤ s.blockLimit - (meterBlock s pre).2 →
    (meterBlock s (pre ++ tx :: rest)).1[pre.length]? = some (some tx.sum) ∧
      (meterBlock s (pre ++ [tx])).2 = (meterBlock s pre).2 + tx.sum

/-- `allBranches` lists every branch of the step model, so the coverage gate, which requires the
corpus to reach each branch it lists apart from `unreachableBranches`, leaves no branch out. -/
def BranchesComplete : Prop := ∀ b : BranchId, b ∈ allBranches

/-- On Unzen, no step of the step model leaves its frame more gas than the frame had before it.
So the gas a step uses in the model, the gas before minus the gas after, is never negative:
where a client agrees with the model, the saturating subtraction or the error a client may have
for a rise in gas never takes effect. -/
def StepGasMonotone : Prop :=
  ∀ (pre : Pre) (r : StepResult), stepOutcome .unzen pre = .ok r → r.gasAfter ≤ pre.gas

/-- On Unzen, only an opcode with a spawn estimate opens a new frame, so every step that is
charged a spawn estimate instead of its gas has one. -/
def SpawnOnlyForSpawnOps : Prop :=
  ∀ (pre : Pre) (r : StepResult), stepOutcome .unzen pre = .ok r → r.outcome = .newFrame →
    unzen.spawnEstimate pre.op ≠ none

/-- The values a step from `pre` converts to `usize`, or adds in `usize`, where the width of
`usize` can change its outcome. For each memory range the opcode reads: its length, which
`as_usize_or_fail!` converts, and, when the length is not zero, the range's end, offset plus
length, which `resize_memory` adds with `saturating_add` and which also bounds the offset that
`as_usize_or_fail!` converts. A zero length converts no offset. RETURNDATACOPY also adds its
source offset, saturated to `usize`, to its length. MLOAD, MSTORE and MSTORE8 access 32, 32 and
1 bytes. A stack item the step does not record counts as 0. -/
def usizeOperands (pre : Pre) : List Nat :=
  let s := fun i => pre.stack.getD i 0
  let range := fun (offset len : Nat) => if len = 0 then [] else [len, offset + len]
  match classify pre.op with
  | .memoryAccess len => [s 0 + len]
  | .mcopy => range (max (s 0) (s 1)) (s 2)
  | .keccak => range (s 0) (s 1)
  | .dataCopy => range (s 0) (s 2)
  | .returndatacopy => range (s 0) (s 2) ++ [s 1 + s 2]
  | .extcodecopy => range (s 1) (s 3)
  | .ret _ => range (s 0) (s 1)
  | .log _ => range (s 0) (s 1)
  | .call =>
    let k := if pre.op = 0xf1 ∨ pre.op = 0xf2 then 3 else 2
    range (s k) (s (k + 1)) ++ range (s (k + 2)) (s (k + 3))
  | .create _ => range (s 1) (s 2)
  | _ => []

/-- On Unzen, a step whose `usizeOperands` are all below 2^32 has the same result on every build:
a 32-bit build, with or without alethia-reth's wide-length adapters, gives the gas after, outcome,
branch and forwarded gas of the 64-bit hosts the corpus records, or the same error. So the builds
can differ only on a step with a length or range end of 2^32 or more. -/
def WidthAgreesWhenOperandsFit : Prop :=
  ∀ (t : Target) (pre : Pre), (∀ v ∈ usizeOperands pre, v < 2 ^ 32) →
    stepOutcomeOn t .unzen pre = stepOutcome .unzen pre

end TaikoSpec.ZkGas.Statements
