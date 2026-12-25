import EtnaModel.Common

/-! The shared Etna SignalService read path. A saved checkpoint answers a proof id first
and, on L2, the EIP-4788 beacon root second (ANCHORLESS sections 4 and 8). The beacon-root
read and the Merkle check are decoded adapters; verifying a proof has no received-signal
state. -/
namespace Etna.Design.SignalService

/-- Its immutables (ANCHORLESS section 4): the authorized syncer and the flag enabling
EIP-4788 on L2. -/
structure L2Config where
  syncer : Nat
  usesBeaconRoots : Bool
  deriving DecidableEq, Repr

/-- A saved checkpoint: a block height of the counterpart chain and the state root there. The id is
an L2 height in the L1 SignalService and an L1 height in the L2 one. -/
structure Saved where
  blockId : Nat
  root : Hash
  deriving DecidableEq, Repr

/-- The newest checkpoint root for a uint48 block id, if present and nonzero. -/
def checkpointStateRoot (store : List Saved) (blockId : Nat) : Option Hash :=
  if blockId < limit48 then
    ((store.find? (·.blockId == blockId)).map Saved.root).filter (· != 0)
  else none

/-- `_getStateRoot`: resolve a proof id independently of the current block's timestamp. A
missing checkpoint can fall back to a nonzero beacon root on L2. A missing or overwritten
entry reads as none. -/
def stateRoot (c : L2Config) (beacon : Nat → Option Hash) (store : List Saved)
    (blockId : Nat) : Option Hash :=
  (checkpointStateRoot store blockId).orElse fun _ =>
    if c.usesBeaconRoots then (beacon blockId).filter (· != 0) else none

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
