import EtnaModel.SignalService

/-! The L1 Bridge's read path on the shared SignalService (RECOV-8-27a, ANCHORLESS section 4).
`processMessage` verifies a signal and consumes it in the same call. A retry of a message left
`RETRIABLE` uses its signal without a proof. Each call reads proof roots through the SignalService's
root resolution at the moment it runs; `Settlement.l1StateRoot` gives that resolution from the
checkpoints in the SignalService. Message invocation is a decoded adapter result. Fees, quotas,
recall, the FAILED and RECALLED statuses and pausing are outside the model. The revocation that a
rollback makes is `Settlement.Revokes`. -/
namespace Etna.Design.Bridge
open SignalService

inductive Status where
  | new
  | retriable
  | done
  deriving DecidableEq, Repr

/-- Decoded adapters: the SignalService's Merkle check and the storage slot of a message's
signal. -/
structure Adapters where
  verifyMerkle : Hash → Hash → Hash → Bool
  signalSlot : Hash → Hash

/-- The Bridge's status of each message hash. -/
structure Contracts where
  status : Hash → Status

def Contracts.setStatus (s : Contracts) (message : Hash) (status : Status) : Contracts :=
  { s with status := fun other ↦ if other = message then status else s.status other }

inductive Call where
  | processMessage (message : Hash) (proof : Option HopProof) (invocationSucceeded : Bool)
  | retryMessage (message : Hash) (invocationSucceeded : Bool)

/-- One call under `resolveRoot`, the SignalService's `_getStateRoot` when the call runs;
`none` is a revert. -/
def step (adapters : Adapters) (resolveRoot : Nat → Option Hash) (s : Contracts) :
    Call → Option Contracts
  | .processMessage message proof invoked =>
    if s.status message = .new then
      match verifySignalReceived resolveRoot adapters.verifyMerkle (adapters.signalSlot message)
          proof with
      | .ok () => some (s.setStatus message (if invoked then .done else .retriable))
      | .error _ => none
    else none
  | .retryMessage message invoked =>
    if s.status message = .retriable ∧ invoked = true then some (s.setStatus message .done)
    else none

/-- A sequence of calls, each with the root resolution it runs under. Landings, a rollback or
later blocks change that resolution between calls. A reverted call leaves the state
unchanged. -/
def run (adapters : Adapters) (s : Contracts) (calls : List ((Nat → Option Hash) × Call)) :
    Contracts :=
  calls.foldl (fun s call ↦ (step adapters call.1 s call.2).getD s) s

end Etna.Design.Bridge
