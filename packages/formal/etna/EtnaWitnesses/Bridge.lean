import EtnaProofs.Bridge

namespace Etna.Design.Bridge.Tests
open SignalService

private def adapters : Adapters := ⟨fun root slot proof ↦ slot < 10 && proof == root, id⟩

private def initial : Contracts := ⟨fun _ ↦ .new⟩

/-- The L1 resolution while checkpoint 40 holds root 50, and after a rollback voids it. -/
private def saved : Nat → Option Hash := stateRoot ⟨11, false⟩ (fun _ ↦ none) [⟨40, 50⟩]
private def voided : Nat → Option Hash := stateRoot ⟨11, false⟩ (fun _ ↦ none) []

private def proof : Option HopProof := some ⟨40, 50, 50⟩

private def statuses (calls : List ((Nat → Option Hash) × Call)) : List Status :=
  [7, 8].map (run adapters initial calls).status

-- A failed invocation leaves the message RETRIABLE. Its retry needs no proof, so voiding the
-- checkpoint does not revoke it, while a NEW message can no longer be proven against it.
example : statuses [(saved, .processMessage 7 proof false), (voided, .retryMessage 7 true),
    (voided, .processMessage 8 proof true)] = [.done, .new] := by decide

-- An empty proof and a wrong root revert, a retry needs a RETRIABLE message and a retry whose
-- invocation fails reverts.
example : statuses [(saved, .processMessage 7 none true),
    (saved, .processMessage 8 (some ⟨40, 51, 51⟩) true), (saved, .retryMessage 8 true)] =
      [.new, .new] ∧
    statuses [(saved, .processMessage 7 proof false), (saved, .retryMessage 7 false)] =
      [.retriable, .new] := by
  decide

-- A message is processed once. A second proof for a consumed message reverts.
example :
    statuses [(saved, .processMessage 7 proof true), (saved, .processMessage 7 proof false)] =
      [.done, .new] := by
  decide

end Etna.Design.Bridge.Tests
