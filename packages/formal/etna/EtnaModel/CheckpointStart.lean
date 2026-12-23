import EtnaModel.LandingSegment
import EtnaModel.NodeRun

/-! A node's start from a landed checkpoint s (DATA-5.4-1, DATA-5.4-3a). CometBFT's light client
authenticates the validator sets that sign s − 2, s − 1 and s from s's Comet hash on the node's own
finalized L1. The node then runs normally from the state after s − 2. The generation's chain id, the
app_hash check, proposer priorities and the bootstrap's own code are outside the model. -/
namespace Etna.Design.CheckpointStart
open PerBlockCommittee (Member)
open PerBlockGuest (BoundaryRules CometHeader)
open L2StakingProtocol (ValidatorIdentity)

/-- The LastValidators, Validators and NextValidators of the state after s − 2: the sets that sign
s − 2, s − 1 and s. -/
structure BootstrapSets where
  last : List Member
  current : List Member
  next : List Member
  deriving DecidableEq, Repr

/-- The light client opens the header at `s` with the trusted Comet hash and reaches the headers at
s − 1 and s − 2 by their successors' last-block hashes. Each header must commit the set supplied for
its height. The sets come from peers: nothing else about them is checked. -/
def lightClientAccepts (rules : BoundaryRules) (s : Nat) (trusted : Hash) (sets : BootstrapSets) :
    Bool :=
  let commits (steps : Nat) (members : List Member) : Bool :=
    ((rules.openCometHeader trusted).bind (LandingSegment.followLinks rules · steps)).any
      fun header ↦ header.height + steps == s &&
        header.validatorsHash == rules.hashValidatorSet members
  commits 0 sets.next && commits 1 sets.current && commits 2 sets.last

/-- The validator state after s − 2 that the bootstrap writes, each set in CometBFT order. -/
def startState (identity : ValidatorIdentity) (s : Nat) (sets : BootstrapSets) :
    ValidatorState.CommitState :=
  ⟨s - 2, ValidatorState.ordered (identity.validators sets.current),
    ValidatorState.ordered (identity.validators sets.next),
    ValidatorState.ordered (identity.validators sets.last)⟩

end Etna.Design.CheckpointStart
