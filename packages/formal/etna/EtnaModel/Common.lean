import Init

/-! Specification state only. Hashes are opaque atoms; cryptographic binding,
L1 authentication, EL execution and EVM journaling are named external boundaries. -/
namespace Etna.Design

abbrev Hash := Nat

def limit48 : Nat := 2^48

def limit256 : Nat := 2^256

/-- Slot 257 landing record, keyed by `height`, three storage words: the packed actual
parent c and generation, then the EL hash and the CometBFT hash (STOR-B-9). The state
root lives only in the SignalService checkpoint. -/
structure Checkpoint where
  height : Nat
  elHash : Hash
  cometHash : Hash
  generation : Nat
  parent : Nat
  deriving DecidableEq, Repr, Inhabited

/-- The checkpoint that `land` gives to the SignalService: (height, hash, stateRoot). The service
stores the state root under the height. It only emits the hash, and `getCheckpoint` returns zero in
its place (ANCHORLESS section 4). -/
structure Signal where
  height : Nat
  hash : Hash
  stateRoot : Hash
  deriving DecidableEq, Repr, Inhabited

end Etna.Design
