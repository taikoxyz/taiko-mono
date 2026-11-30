import EtnaModel.Common

/-! The shared Etna SignalService read path. Root resolution and the Merkle check are
decoded adapters; verifying a proof has no received-signal state. -/
namespace Etna.Design.SignalService

structure HopProof where
  blockId : Nat
  rootHash : Hash
  merkleProof : Hash

inductive ProofError where
  | emptyProof
  | checkpointNotFound
  | invalidProof

def verifySignalReceived (resolveRoot : Nat → Option Hash)
    (verifyMerkle : Hash → Hash → Hash → Bool) (slot : Hash) (proof : Option HopProof) :
    Except ProofError Unit := do
  let some hop := proof | throw .emptyProof
  let some root := (resolveRoot hop.blockId).filter (· != 0) | throw .checkpointNotFound
  if root == hop.rootHash && verifyMerkle root slot hop.merkleProof then
    return ()
  else
    throw .invalidProof

def proveSignalReceived (resolveRoot : Nat → Option Hash)
    (verifyMerkle : Hash → Hash → Hash → Bool) (slot : Hash) (proof : Option HopProof) :
    Except ProofError Nat :=
  (verifySignalReceived resolveRoot verifyMerkle slot proof).map (fun _ ↦ 0)

end Etna.Design.SignalService
