import EtnaProofs.Bridge

namespace Etna.Design.Bridge.Tests
open SignalService

private def adapters : Adapters :=
  ⟨⟨11, false⟩, fun root slot proof ↦ slot < 10 && proof == root, id⟩

private def initial : Contracts := ⟨[⟨40, 50⟩], fun _ ↦ none, fun _ ↦ .new⟩

private def proof : Option HopProof := some ⟨40, 50, 50⟩

/-- A rollback voids the checkpoint the proof used. -/
private def voided : Call := .roots [] fun _ ↦ none

private def statuses (calls : List Call) : List Status :=
  [7, 8].map (run adapters initial calls).status

-- A failed invocation leaves the message RETRIABLE. Its retry needs no proof, so voiding the
-- checkpoint does not revoke it, while a NEW message can no longer be proven against it.
example : statuses [.processMessage 7 proof false, voided, .retryMessage 7 true,
    .processMessage 8 proof true] = [.done, .new] := by decide

-- An empty proof and a wrong root revert, a retry needs a RETRIABLE message and a retry whose
-- invocation fails reverts.
example : statuses [.processMessage 7 none true, .processMessage 8 (some ⟨40, 51, 51⟩) true,
    .retryMessage 8 true] = [.new, .new] ∧
    statuses [.processMessage 7 proof false, .retryMessage 7 false] = [.retriable, .new] := by
  decide

-- A message is processed once. A second proof for a consumed message reverts.
example : statuses [.processMessage 7 proof true, .processMessage 7 proof false] =
    [.done, .new] := by decide

end Etna.Design.Bridge.Tests
