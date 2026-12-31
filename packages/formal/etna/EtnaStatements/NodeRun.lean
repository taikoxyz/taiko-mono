import EtnaModel.NodeRun
import EtnaModel.LandingSegment

namespace Etna.Design.Statements
open NodeRun LandingSegment
open PerBlockCommittee (GenerationOrigin Member Rules signingSet)
open PerBlockGuest (BoundaryRules VerifyVote)
open L2StakingProtocol (advanceValidators cometValidators genesisValidators)
open ValidatorState (CommitState)

/-- At every validator state a node's run reaches, a target that passes `validMembers` is
accepted: FinalizeBlock's update list commits, and the CometBFT set it schedules for H + 2 has
exactly the target's keys and powers, whether it changes some members or replaces all of them
(COMM-4.3-8, COMM-4.3-13, COMM-4.3-13a). The addresses must be lossless on the target's keys too:
CometBFT refuses two updates of one address, and `validMembers` compares only keys. -/
def NodeUpdateAccepted : Prop :=
  ∀ {rules : Rules} {address : Hash → Nat} {origin : GenerationOrigin} {originKeys : List Hash}
      {chainGeneration : Nat} {staking : L2Staking.State} {genesis validators : CommitState}
      {blocks : List BlockInput} {trace : List NodeBlock} {target : List Member},
    lossless address (signingKeys rules origin originKeys (nodeInput trace)) →
    lossless address (· ∈ target.map Member.key) →
    genesisValidators rules address origin originKeys = some genesis →
    nodeRun rules address origin chainGeneration staking genesis blocks = some trace →
    validators ∈ genesis :: trace.map NodeBlock.validators →
    PerBlockCommittee.validMembers rules target = true →
    ∃ next, advanceValidators address validators target = some next ∧
      next.height = validators.height + 1 ∧ next.current = validators.next ∧
      (cometWeights next.next).Perm (weights target)

/-- Under execution equivalence, the guest and the node agree at every landed height: the set
the guest checks at H, read over the landed post-states, is the node's 4.3 set at H, and the
node's state at H − 1 holds exactly that set, in CometBFT order, to sign H. No vote of the node is
modeled. Execution equivalence says each landed block carries the decision words of the node's
post-state at its height. The node's genesis and the landings open the same key list, `originKeys`,
for the origin's fallback key hash. The address premise is that of `node_signs_4_3`, and the guest
premises are those of `landed_run_covered`. -/
def NodeSignsLanded : Prop :=
  ∀ {rules : BoundaryRules} {verify : VerifyVote} {chainId : String} {address : Hash → Nat}
      {origin : GenerationOrigin} {originKeys : List Hash} {chainGeneration : Nat}
      {staking : L2Staking.State} {genesis : CommitState} {blocks : List BlockInput}
      {trace : List NodeBlock} {start : Segment} {run : List Segment} {blk : SegmentBlock},
    lossless address (signingKeys rules.committee origin originKeys (nodeInput trace)) →
    genesisValidators rules.committee address origin originKeys = some genesis →
    nodeRun rules.committee address origin chainGeneration staking genesis blocks = some trace →
    rules.SetHashBinds (setsRead rules origin originKeys (start :: run)) →
    (∀ seg ∈ start :: run, ∀ last ∈ seg.blocks.getLast?,
      rules.openParentDecision last.header.height last.elHash = some last.input) →
    start.checkpoint.height = origin.height →
    consecutive (start :: run) = true →
    (∀ seg ∈ start :: run, acceptSegment rules verify chainId origin originKeys seg = true) →
    (∀ b ∈ (start :: run).flatMap Segment.blocks,
      nodeInput trace b.header.height = some b.input) →
    blk ∈ (start :: run).flatMap Segment.blocks →
    ∃ members,
      signingSet rules.committee origin originKeys
          (landedInput ((start :: run).flatMap Segment.blocks)) blk.header.height =
        some members ∧
      signingSet rules.committee origin originKeys (nodeInput trace) blk.header.height =
        some members ∧
      ∃ s ∈ genesis :: trace.map NodeBlock.validators, s.height + 1 = blk.header.height ∧
        s.current = ValidatorState.ordered (cometValidators address members)

end Etna.Design.Statements
