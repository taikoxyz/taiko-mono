import EtnaModel.Gas

namespace Etna.Design.Gas

private theorem fold_totals {gasLimit baseFee : Nat} {txs : List Tx} {start last : Totals}
    (bounded : start.gasUsed ≤ gasLimit)
    (ok : txs.foldlM (includeTx gasLimit baseFee) start = some last) :
    last.gasUsed ≤ gasLimit ∧
    last.execution = start.execution + (txs.map Tx.execution).sum ∧
    last.state = start.state + (txs.map Tx.state).sum ∧
    last.blockValue = start.blockValue +
      (txs.map fun tx ↦ tx.charged * (baseFee + tx.tip)).sum := by
  induction txs generalizing start with
  | nil =>
    change some start = some last at ok
    cases ok
    simp [bounded]
  | cons tx txs ih =>
    rw [List.foldlM_cons] at ok
    unfold includeTx at ok
    split at ok
    next checks =>
      simp only [Option.bind_eq_bind, Option.bind_some] at ok
      have bound := ih (by simp only [Totals.gasUsed]; omega) ok
      simpa only [List.map_cons, List.sum_cons, Nat.add_assoc] using bound
    next => contradiction

/-- The header and fees account for the whole list. Each receipt charges exactly its
transaction and every earlier one, with no bound on the final receipt from the block limit. -/
theorem block_accounting {gasLimit baseFee : Nat} {call : SystemCall} {txs : List Tx}
    {result : Result} (ok : block gasLimit baseFee call txs = some result) :
    result.totals.gasUsed ≤ gasLimit ∧
    result.totals.gasUsed = max (txs.map Tx.execution).sum (txs.map Tx.state).sum ∧
    result.totals.blockValue = (txs.map fun tx ↦ tx.charged * (baseFee + tx.tip)).sum ∧
    result.receipts.length = txs.length ∧
    ∀ i, i < txs.length →
      result.receipts[i]? = some (((txs.take (i + 1)).map Tx.charged).sum) := by
  unfold block at ok
  cases run : txs.foldlM (includeTx gasLimit baseFee) {} with
  | none => simp [run] at ok
  | some last =>
    simp only [run, Option.bind_eq_bind, Option.bind_some, pure, Option.some.injEq] at ok
    subst result
    obtain ⟨bound, execution, state, value⟩ := fold_totals (by simp [Totals.gasUsed]) run
    refine ⟨bound, ?_, ?_, ?_, ?_⟩
    · simp [Totals.gasUsed, execution, state]
    · simpa using value
    · simp
    · intro i hi
      simp [hi, List.sum_eq_foldl_nat, ← List.map_take]

/-- Either admission shortfall invalidates the whole list, regardless of the actual cost
of the next transaction or the remaining suffix. -/
theorem block_rejects_overrun {gasLimit baseFee : Nat} {call : SystemCall}
    {before after : List Tx} {tx : Tx}
    (over : gasLimit < (before.map Tx.execution).sum + min tx.limit (2^24) ∨
      gasLimit < (before.map Tx.state).sum + tx.limit) :
    block gasLimit baseFee call (before ++ tx :: after) = none := by
  unfold block
  rw [List.foldlM_append]
  cases run : before.foldlM (includeTx gasLimit baseFee) {} with
  | none => rfl
  | some current =>
    obtain ⟨-, execution, state, -⟩ := fold_totals (by simp [Totals.gasUsed]) run
    simp only [Nat.zero_add] at execution state
    have denied : includeTx gasLimit baseFee current tx = none := by
      unfold includeTx
      split
      · omega
      · rfl
    simp [denied]

/-- Execution and state costs share a single 40M frame. Changing that frame's outcome
cannot change either gas total, any receipt or the block value for a fixed list of meters. -/
theorem system_call_independent {gasLimit baseFee : Nat} {call : SystemCall} {txs : List Tx}
    {result : Result} (ok : block gasLimit baseFee call txs = some result) (other : SystemCall) :
    block gasLimit baseFee other txs = some
      { result with
        systemSucceeded := other.returned &&
          decide (other.execution + other.state ≤ 40000000) } := by
  unfold block at *
  cases run : txs.foldlM (includeTx gasLimit baseFee) {} with
  | none => simp [run] at ok
  | some last =>
    simp [run] at ok
    subst result
    rfl

/-- Block one has a fixed fee. Every fee respects the chain minimum and the 1 gwei cap. -/
theorem next_base_fee_bounds (chainId grandparentTime : Nat) (p : Parent) :
    let fee := nextBaseFee chainId grandparentTime p
    (p.height = 0 → fee = 25000000) ∧
    (if chainId = 167000 then 10000000 else 5000000) ≤ fee ∧ fee ≤ 1000000000 := by
  simp only [nextBaseFee]
  split
  · split <;> simp
  next h =>
    exact ⟨fun zero ↦ (h zero).elim,
      Nat.le_min.mpr ⟨Nat.le_max_right .., by split <;> decide⟩,
      Nat.min_le_right ..⟩

end Etna.Design.Gas
