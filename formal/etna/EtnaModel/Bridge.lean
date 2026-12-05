import EtnaModel.SignalService

/-! The L1 Bridge's read path on the shared SignalService (RECOV-8-27a, ANCHORLESS section 4).
`processMessage` verifies a signal and consumes it in the same call. A retry of a message left
`RETRIABLE` uses its signal without a proof. Message invocation is a decoded adapter result.
Fees, quotas, recall, the FAILED and RECALLED statuses, pausing and rollback are outside the
model. -/
namespace Etna.Design.Bridge
open SignalService

inductive Status where
  | new
  | retriable
  | done
  deriving DecidableEq, Repr

/-- Decoded adapters: the SignalService's immutables, its Merkle check and the storage slot of
a message's signal. -/
structure Adapters where
  signalService : L2Config
  verifyMerkle : Hash → Hash → Hash → Bool
  signalSlot : Hash → Hash

/-- The SignalService's two root sources and the Bridge's status of each message hash. -/
structure Contracts where
  checkpoints : List Saved
  beaconRoot : Nat → Option Hash
  status : Hash → Status

def Contracts.resolveRoot (adapters : Adapters) (s : Contracts) : Nat → Option Hash :=
  stateRoot adapters.signalService s.beaconRoot s.checkpoints

def Contracts.setStatus (s : Contracts) (message : Hash) (status : Status) : Contracts :=
  { s with status := fun other ↦ if other = message then status else s.status other }

inductive Call where
  /-- Landings, a rollback or later blocks replace the checkpoint store and EIP-4788 roots. -/
  | roots (checkpoints : List Saved) (beaconRoot : Nat → Option Hash)
  | processMessage (message : Hash) (proof : Option HopProof) (invocationSucceeded : Bool)
  | retryMessage (message : Hash) (invocationSucceeded : Bool)

/-- One call; `none` is a revert. -/
def step (adapters : Adapters) (s : Contracts) : Call → Option Contracts
  | .roots checkpoints beaconRoot => some { s with checkpoints, beaconRoot }
  | .processMessage message proof invoked =>
    if s.status message = .new then
      match verifySignalReceived (s.resolveRoot adapters) adapters.verifyMerkle
          (adapters.signalSlot message) proof with
      | .ok () => some (s.setStatus message (if invoked then .done else .retriable))
      | .error _ => none
    else none
  | .retryMessage message invoked =>
    if s.status message = .retriable ∧ invoked = true then some (s.setStatus message .done)
    else none

/-- A sequence of calls; a reverted call leaves the state unchanged. -/
def run (adapters : Adapters) (s : Contracts) (calls : List Call) : Contracts :=
  calls.foldl (fun s call ↦ (step adapters s call).getD s) s

end Etna.Design.Bridge
