import EtnaModel.L2StakingProtocol

/-! A node's run of one generation: the CometBFT genesis at the origin o, then for each block H
from o + 1 on, H's block start on its parent's post-state, the staking calls of H's transactions and
the validator update that FinalizeBlock(H) returns. The rest of EL execution, the ABCI transport
and consensus are outside the model. -/
namespace Etna.Design.NodeRun
open PerBlockCommittee (DecisionInput GenerationOrigin Member Rules)
open L2StakingProtocol (BlockStartInput ValidatorIdentity)

/-- On `keys`, the adapter's key labels and addresses are injective and fit CometBFT's widths. No
adapter is injective on every valid key, because there are more of them than 160-bit addresses, so
each theorem names the keys it needs. That those keys have distinct addresses is a cryptographic
premise. -/
def lossless (identity : ValidatorIdentity) (keys : Hash → Prop) : Prop :=
  ∀ key other, keys key → keys other →
    identity.keyId key < limit256 ∧ identity.address key < 2^160 ∧
      (identity.keyId key = identity.keyId other → key = other) ∧
      (identity.address key = identity.address other → key = other)

/-- The keys and powers of a CometBFT validator set. -/
def cometWeights (set : List ValidatorState.Validator) : List (Hash × Nat) :=
  set.map fun v ↦ (v.key, v.power)

/-- The leaves of the stock `validators_hash` of a 4.3 set: its keys and powers in CometBFT
order. -/
def stockLeaves (address : Hash → Nat) (members : List Member) : List (Hash × Nat) :=
  cometWeights (ValidatorState.ordered (ValidatorIdentity.validators ⟨id, address⟩ members))

/-- The keys and powers CometBFT receives for a 4.3 set. -/
def weights (identity : ValidatorIdentity) (members : List Member) : List (Hash × Nat) :=
  members.map fun m ↦ (identity.keyId m.key, m.power)

/-- Block H of a node's run: H's post-state staking, the validator state committed at H and the
4.3 decision words of H's post-state. -/
structure NodeBlock where
  staking : L2Staking.State
  validators : ValidatorState.CommitState
  input : DecisionInput
  deriving DecidableEq

/-- One block of a run: its block start and the staking calls its transactions make, each with its
timestamp and caller. -/
structure BlockInput extends BlockStartInput where
  adapters : L2Staking.Adapters
  transactions : List (Nat × Nat × L2Staking.Action)

/-- The staking state after a block's transactions. A call that reverts changes nothing. -/
def afterTransactions (height : Nat) (block : BlockInput) (staking : L2Staking.State) :
    L2Staking.State :=
  L2Staking.runCalls block.adapters staking
    (block.transactions.map fun (timestamp, caller, action) ↦
      (height, .transaction timestamp caller action))

/-- The blocks after the committed validator state `validators`. Each runs its block start and its
transactions on its parent's post-state and applies the target to the validator state; a failure
stops the run. -/
def nodeRun (rules : Rules) (identity : ValidatorIdentity) (origin : GenerationOrigin)
    (chainGeneration : Nat) :
    L2Staking.State → ValidatorState.CommitState → List BlockInput → Option (List NodeBlock)
  | _, _, [] => some []
  | staking, validators, block :: rest => do
    let result ← L2StakingProtocol.blockStart rules staking origin validators chainGeneration
      block.toBlockStartInput
    let next ← L2StakingProtocol.advanceValidators identity validators result.target
    let post := afterTransactions (validators.height + 1) block result.staking
    let later ← nodeRun rules identity origin chainGeneration post next rest
    return ⟨post, next, ⟨L2StakingProtocol.snapshotWords post.snapshot,
      block.anchor, block.fallbackKeys⟩⟩ :: later

/-- The 4.3 decision words of the post-state of the run's block at `height`. -/
def nodeInput (trace : List NodeBlock) (height : Nat) : Option DecisionInput :=
  (trace.find? (·.validators.height == height)).map (·.input)

/-- The keys of a run: those of every 4.3 set that the origin and the post-states `inputAt` give. -/
def signingKeys (rules : Rules) (origin : GenerationOrigin) (originKeys : List Hash)
    (inputAt : Nat → Option DecisionInput) (key : Hash) : Prop :=
  ∃ height members, PerBlockCommittee.signingSet rules origin originKeys inputAt height =
    some members ∧ key ∈ members.map Member.key

end Etna.Design.NodeRun
