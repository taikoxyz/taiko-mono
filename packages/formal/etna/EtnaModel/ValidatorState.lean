import EtnaModel.Common

/-! The validator sets stock CometBFT v0.40.1 keeps for consecutive heights:
`updateWithChangeSet` in types/validator_set.go, `updateState` in state/execution.go and
`MakeGenesisState` in state/state.go, over keys, addresses and powers. Keys and their
authenticated secp256k1eth addresses are decoded inputs. Proposer selection is stock. -/
namespace Etna.Design.ValidatorState

def maxPower : Nat := (2^63-1)/8

/-- A validator. An ABCI update has the same fields, and power 0 removes its address. -/
structure Validator where
  key : Hash
  address : Nat
  power : Nat
  deriving DecidableEq, Repr, Inhabited

/-- The state after the block at `height`. Each set is in CometBFT order. -/
structure CommitState where
  /-- Logical committed height. At genesis this is Etna's origin, even though stock
  LastBlockHeight is zero until its first commit at InitialHeight = origin + 1. -/
  height : Nat
  /-- The set that signs `height + 1`. -/
  current : List Validator
  /-- The set that signs `height + 2`. -/
  next : List Validator
  /-- The set that signed `height`; empty at genesis. -/
  last : List Validator
  deriving DecidableEq, Repr, Inhabited

def total (xs : List Validator) : Nat := (xs.map Validator.power).sum

/-- A compressed key has 33 bytes and an address 20. -/
def fits (v : Validator) : Bool := decide (v.key < 256 * limit256 ∧ v.address < 2^160)

def validMembers (xs : List Validator) : Bool := decide
  (xs ≠ [] ∧ (xs.map Validator.address).Nodup ∧ (xs.map Validator.key).Nodup ∧
    total xs ≤ maxPower ∧ ∀ v ∈ xs, fits v ∧ 0 < v.power)

def insertOrdered (a : Validator) : List Validator → List Validator
  | [] => [a]
  | b :: rest => if b.power < a.power ∨ (a.power = b.power ∧ a.address ≤ b.address)
    then a :: b :: rest else b :: insertOrdered a rest

/-- CometBFT order: power descending, then address ascending. -/
def ordered : List Validator → List Validator
  | [] => []
  | a :: rest => insertOrdered a (ordered rest)

/-- Each update replaces or adds the validator at its address, or removes it at power 0. -/
def merge (set changes : List Validator) : List Validator :=
  set.filter (fun v ↦ !changes.any (·.address == v.address)) ++ changes.filter (·.power != 0)

/-- Refuses two updates of one address, the removal of an unknown address, and an empty or
invalid result. -/
def update (set changes : List Validator) : Option (List Validator) :=
  if changes = [] then some set
  else if (changes.map Validator.address).Nodup ∧ changes.all fits ∧
      (∀ c ∈ changes, c.power = 0 → set.any (·.address == c.address)) ∧
      validMembers (merge set changes) then
    some (ordered (merge set changes))
  else none

/-- The genesis set signs the first two heights. -/
def genesis (origin : Nat) (xs : List Validator) : Option CommitState :=
  if xs = [] then none else (update [] xs).map fun set ↦ ⟨origin,set,set,[]⟩

/-- updateState: H's changes affect NextValidators for H+2, not Validators for H+1. -/
def commit (s : CommitState) (changes : List Validator) : Option CommitState :=
  (update s.next changes).map fun next ↦ ⟨s.height+1,s.next,next,s.current⟩

/-- The ABCI update list from `old` to `target`: each target validator that `old` does not
already hold, and power 0 for each old address `target` drops. -/
def changesFor (old target : List Validator) : List Validator :=
  target.filter (fun v ↦ !old.contains v) ++
    (old.filter fun v ↦ !target.any (·.address == v.address)).map fun v ↦ { v with power := 0 }

end Etna.Design.ValidatorState
