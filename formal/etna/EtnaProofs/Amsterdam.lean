import EtnaModel.Amsterdam
import EtnaProofs.Gas

namespace Etna.Design.Amsterdam

/-- The trace has no request-processing suffix. Every transaction, including one with
no accesses, occupies its own index after the single block-start entry. -/
theorem access_indices (r : Replay) :
    r.trace.length = r.executed.length + 1 ∧
    r.trace[0]? = some r.systemAccesses ∧
    ∀ i : Nat, r.trace[i + 1]? = r.executed[i]?.map Executed.accesses := by
  simp [Replay.trace]

/-- Admission binds the full signed sequence to the replay and its receipt count.
The header and list limits hold together, independent of whether staking returned. -/
theorem validated_payload {e : Engine} {parent : Parent} {gasLimit : Nat} {signed : Block}
    {result : Gas.Result} (ok : validate e parent gasLimit signed = some result) :
    signed.header.number = parent.height + 1 ∧
    signed.header.slotNumber = signed.header.number ∧
    signed.header.parentHash = parent.blockHash ∧
    signed.header.gasLimit = gasLimit ∧
    signed.header.difficulty = 0 ∧
    blockBytes e.headerBytes signed ≤ 124000 ∧
    result.receipts.length = signed.transactions.length ∧
    signed.header.gasUsed ≤ gasLimit ∧
    ∃ r, e.getPayloadV6 ⟨parent.height + 1, gasLimit⟩ signed.transactions = some r ∧
      r.header = signed.header ∧
      r.executed.map Executed.transaction = signed.transactions ∧
      (e.canonical r.trace).items ≤ gasLimit / 2000 ∧
      r.accessListRlp = (e.canonical r.trace).rlp ∧
      e.keccak (e.canonical r.trace).rlp = signed.header.blockAccessListHash ∧
      e.newPayloadV5 signed r.accessListRlp = true := by
  simp only [validate] at ok
  split at ok
  next checks =>
    obtain ⟨height, slot, parentHash, limit, difficulty, size⟩ := checks
    cases build : e.getPayloadV6 ⟨parent.height + 1, gasLimit⟩ signed.transactions with
    | none => simp [build] at ok
    | some r =>
      cases run : Gas.block gasLimit signed.header.baseFee r.staking
          (r.executed.map Executed.meter) with
      | none => simp [build, run] at ok
      | some gas =>
        simp only [build, run, Option.bind_eq_bind, Option.bind_some] at ok
        split at ok
        next checks =>
          cases ok
          obtain ⟨same, gasUsed, items, canonical, digest, imported⟩ := checks
          obtain ⟨bound, -, -, count, -⟩ := Gas.block_accounting run
          have txs := congrArg Block.transactions same
          refine ⟨height, slot.trans height.symm, parentHash, limit, difficulty, size,
            ?_, gasUsed ▸ bound, r, rfl, congrArg Block.header same, txs, items, canonical, digest, ?_⟩
          · rw [← txs, count]
            simp [Replay.block]
          · rwa [← same]
        next => contradiction
  next => contradiction

end Etna.Design.Amsterdam
