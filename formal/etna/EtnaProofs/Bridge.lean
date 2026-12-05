import EtnaModel.Bridge

namespace Etna.Design.Bridge
open SignalService

private theorem run_cons (adapters : Adapters) (s : Contracts) (call : Call) (rest : List Call) :
    run adapters s (call :: rest) = run adapters ((step adapters s call).getD s) rest := rfl

/-- Only an accepted `processMessage` for the message itself moves it out of NEW. -/
private theorem step_leaves_new {adapters : Adapters} {s t : Contracts} {call : Call}
    {message : Hash} (fresh : s.status message = .new) (accepted : step adapters s call = some t)
    (moved : t.status message ≠ .new) :
    ∃ proof invoked, call = .processMessage message proof invoked ∧
      verifySignalReceived (s.resolveRoot adapters) adapters.verifyMerkle
        (adapters.signalSlot message) proof = .ok () := by
  cases call with
  | roots checkpoints beaconRoot =>
    cases Option.some.inj accepted
    exact absurd fresh moved
  | processMessage other proof invoked =>
    simp only [step] at accepted
    split at accepted
    · split at accepted
      next verified =>
        cases Option.some.inj accepted
        by_cases same : message = other
        · subst same
          exact ⟨proof, invoked, rfl, verified⟩
        · simp [Contracts.setStatus, same, fresh] at moved
      next => contradiction
    · contradiction
  | retryMessage other invoked =>
    simp only [step] at accepted
    split at accepted
    next checks =>
      cases Option.some.inj accepted
      by_cases same : message = other
      · subst same
        rw [fresh] at checks
        exact absurd checks.1 (by decide)
      · simp [Contracts.setStatus, same, fresh] at moved
    next => contradiction

/-- Each message that a sequence of calls leaves RETRIABLE or DONE was processed by a call
whose proof `verifySignalReceived` accepted against the root resolved at that call. Later
changes to the roots, including voided checkpoints, do not revisit it. -/
theorem consumed_message_was_verified (adapters : Adapters) (s : Contracts) (calls : List Call)
    (message : Hash) (fresh : s.status message = .new)
    (consumed : (run adapters s calls).status message = .retriable ∨
      (run adapters s calls).status message = .done) :
    ∃ before proof invoked after,
      calls = before ++ Call.processMessage message proof invoked :: after ∧
      (run adapters s before).status message = .new ∧
      verifySignalReceived ((run adapters s before).resolveRoot adapters) adapters.verifyMerkle
        (adapters.signalSlot message) proof = .ok () := by
  have moved : (run adapters s calls).status message ≠ .new := by
    rcases consumed with status | status <;> rw [status] <;> decide
  clear consumed
  induction calls generalizing s with
  | nil => exact absurd fresh moved
  | cons call rest ih =>
    rw [run_cons] at moved
    cases stepped : step adapters s call with
    | none =>
      rw [stepped, Option.getD_none] at moved
      obtain ⟨before, proof, invoked, after, split, status, verified⟩ := ih s fresh moved
      refine ⟨call :: before, proof, invoked, after, by rw [split]; rfl, ?_, ?_⟩ <;>
        rw [run_cons, stepped, Option.getD_none] <;> assumption
    | some t =>
      rw [stepped, Option.getD_some] at moved
      by_cases still : t.status message = .new
      · obtain ⟨before, proof, invoked, after, split, status, verified⟩ := ih t still moved
        refine ⟨call :: before, proof, invoked, after, by rw [split]; rfl, ?_, ?_⟩ <;>
          rw [run_cons, stepped, Option.getD_some] <;> assumption
      · obtain ⟨proof, invoked, processed, verified⟩ := step_leaves_new fresh stepped still
        exact ⟨[], proof, invoked, rest, by rw [processed]; rfl, fresh, verified⟩

end Etna.Design.Bridge
