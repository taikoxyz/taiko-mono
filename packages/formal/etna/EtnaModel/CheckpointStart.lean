import EtnaModel.LandingSegment
import EtnaModel.NodeRun

/-! A node's start from a landed checkpoint s (DATA-5.4-1, DATA-5.4-3a). CometBFT's light client
authenticates the validator sets that sign s − 2, s − 1 and s from s's Comet hash on the node's own
finalized L1. The node then runs normally from the state after s − 2. The generation's chain id, the
commit and the app_hash of the header at s − 1, proposer priorities and the bootstrap's own code are
outside the model. -/
namespace Etna.Design.CheckpointStart
open PerBlockCommittee (Member)
open PerBlockGuest (BoundaryRules CometHeader)
open L2StakingProtocol (cometValidators)

/-- The LastValidators, Validators and NextValidators of the state after s − 2: the sets that sign
s − 2, s − 1 and s. -/
structure BootstrapSets where
  last : List Member
  current : List Member
  next : List Member
  deriving DecidableEq, Repr

/-- The light client opens the header at `s` with the trusted Comet hash and follows two last-block
hashes to the header at s − 2. The two headers commit the sets that sign s and s − 2, and the header
at s − 2 names the set that signs s − 1. The client accepts any header at s − 1 with a commit of that
named set, so the model reads no set from it. The sets come from peers: nothing else about them is
checked. -/
def lightClientAccepts (rules : BoundaryRules) (s : Nat) (trusted : Hash) (sets : BootstrapSets) :
    Bool :=
  (rules.openCometHeader trusted).any fun header ↦
    header.height == s && header.validatorsHash == rules.hashValidatorSet sets.next &&
      (LandingSegment.followLinks rules header 2).any fun below ↦
        below.height + 2 == s && below.validatorsHash == rules.hashValidatorSet sets.last &&
          below.nextValidatorsHash == rules.hashValidatorSet sets.current

/-- The validator state after s − 2 that the bootstrap writes, each set in CometBFT order. -/
def startState (address : Hash → Nat) (s : Nat) (sets : BootstrapSets) :
    ValidatorState.CommitState :=
  ⟨s - 2, ValidatorState.ordered (cometValidators address sets.current),
    ValidatorState.ordered (cometValidators address sets.next),
    ValidatorState.ordered (cometValidators address sets.last)⟩

end Etna.Design.CheckpointStart
