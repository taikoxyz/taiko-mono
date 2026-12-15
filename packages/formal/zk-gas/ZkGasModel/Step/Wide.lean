import ZkGasModel.Step.Memory

/-!
# alethia-reth's wide-length adapters

On a 32-bit build, `as_usize_or_fail!` rejects a length of 2^32 or more with `InvalidOperandOOG`
before the instruction charges for it, so the step keeps its gas where a 64-bit build charges the
length's words or data and, unable to pay, spends all of it. alethia-reth (commit
`7811db14abd555119b006b09d17ad8bd4f8a8747`, `crates/evm/src/zk_gas/operands.rs`) closes that gap
for the instructions that charge for a length right after converting it: KECCAK256 (0x20),
CALLDATACOPY (0x37), CODECOPY (0x39), EXTCODECOPY (0x3c), MCOPY (0x5e) and LOG0..LOG4
(0xa0..0xa4). `install` replaces them with `wide_length` when `target_pointer_width = "32"` and
the fork has a zk gas schedule, which Unzen has, in the instruction table that plain and
inspected execution share (`crates/evm/src/factory.rs:70`, `:95`). A 64-bit build keeps revm's
instructions.

`wide_length` reads the length from the stack before the instruction (`skipped_charge`), runs
revm's instruction, and when that ended with `InvalidOperandOOG` without charging anything
(`restore_length_charge`) and the length is above `u32::MAX` and at most `u64::MAX`, charges
what the 64-bit instruction charges for that length: `per_word.saturating_mul(len.div_ceil(32))`,
or `log_cost(n, len)` for LOGn. A charge the frame cannot pay becomes `OutOfGas`, which spends all
gas; one it can pay stays charged and the step still halts with `InvalidOperandOOG`, keeping the
rest. A length of 2^64 or more keeps revm's halt, as on a 64-bit build.

revm converts the length first in each of these instructions, after the static frame check of
LOGn and the stack pops, so the halt `wide_length` acts on is exactly the instruction's
length branch (`WideLength.sizeAbove`) keeping the gas it was given.
-/
namespace TaikoSpec.ZkGas

/-- One instruction `wide_length` replaces. -/
structure WideLength where
  /-- The stack item that is the length (`skipped_charge`'s `index`). -/
  index : Nat
  /-- What the 64-bit instruction charges for a length below 2^64. -/
  charge : Nat → Nat
  /-- The branch of revm's halt on the length, which keeps the gas. -/
  sizeAbove : BranchId
  /-- The branch of the charge's shortfall, which spends all gas. -/
  oog : BranchId

/-- `u32::MAX`. -/
def u32Max : Nat := 2 ^ 32 - 1

/-- `wide_length` with `gas` left after the static charge, around `r`, the result of revm's
32-bit instruction on `pre`. -/
def widenLength (pre : Pre) (gas : Nat) (w : WideLength) (r : StepResult) : StepResult :=
  match pre.stack[w.index]? with
  | some len =>
    if r.branch = w.sizeAbove ∧ u32Max < len ∧ len ≤ u64Max then
      if gas < w.charge len then haltSpendingAll w.oog
      else haltKeeping (gas - w.charge len) w.sizeAbove
    else r
  | none => r

end TaikoSpec.ZkGas
