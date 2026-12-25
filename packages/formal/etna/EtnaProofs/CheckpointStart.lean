import EtnaModel.CheckpointStart
import EtnaProofs.NodeRun
import EtnaProofs.L2StakingProtocol

namespace Etna.Design.CheckpointStart
open PerBlockCommittee (GenerationOrigin Member signingSet validMembers)
open PerBlockGuest (BoundaryRules CometHeader VerifyVote)
open LandingSegment (Segment SegmentBlock acceptSegment consecutive followLinks landedInput setsRead)
open L2StakingProtocol (BlockStartInput ValidatorIdentity genesisValidators)
open NodeRun (NodeBlock lossless nodeInput nodeRun signingKeys)
open ValidatorState (CommitState)

private theorem lightClientAccepts_iff {rules : BoundaryRules} {s : Nat} {trusted : Hash}
    {sets : BootstrapSets} {header : CometHeader}
    (opens : rules.openCometHeader trusted = some header) :
    lightClientAccepts rules s trusted sets = true ↔
      header.height = s ∧ header.validatorsHash = rules.hashValidatorSet sets.next ∧
        ∃ below, followLinks rules header 2 = some below ∧ below.height + 2 = s ∧
          below.validatorsHash = rules.hashValidatorSet sets.last ∧
          below.nextValidatorsHash = rules.hashValidatorSet sets.current := by
  simp [lightClientAccepts, opens, Option.any_eq_true, and_assoc]

/-- From a landed block, `steps` last-block hashes lead to the header of the landed block that many
heights below, as long as that height is above the origin. -/
private theorem landed_ancestors {rules : BoundaryRules} {base : Nat} {blocks : List SegmentBlock}
    (chain : ∀ (index : Nat) (inRange : index < blocks.length),
      blocks[index].header.height = base + 1 + index ∧
      rules.openCometHeader blocks[index].cometHash = some blocks[index].header ∧
      ∀ (next : index + 1 < blocks.length),
        blocks[index + 1].header.lastBlockHash = some blocks[index].cometHash)
    {blk : SegmentBlock} (landed : blk ∈ blocks) :
    ∀ steps, base + steps < blk.header.height →
      ∃ below ∈ blocks, below.header.height + steps = blk.header.height ∧
        followLinks rules blk.header steps = some below.header
  | 0, _ => ⟨blk, landed, rfl, rfl⟩
  | steps + 1, above => by
    obtain ⟨upper, member, height, reached⟩ := landed_ancestors chain landed steps (by omega)
    obtain ⟨index, inRange, rfl⟩ := List.mem_iff_getElem.mp member
    have own := (chain index inRange).1
    cases index with
    | zero => omega
    | succ index =>
      have before := chain index (by omega)
      refine ⟨blocks[index], List.getElem_mem _, by omega, ?_⟩
      simp only [followLinks, reached, Option.bind_some, before.2.2 inRange, before.2.1]

/-- Each block of a run extends the state of the block before it: a run resumed from the state at
any of its blocks gives the rest of the trace. -/
private theorem nodeRun_resumes {rules : PerBlockCommittee.Rules} {identity : ValidatorIdentity}
    {origin : GenerationOrigin} {chainGeneration : Nat} :
    ∀ {blocks : List NodeRun.BlockInput} {staking : L2Staking.State} {validators : CommitState}
      {trace : List NodeBlock},
    nodeRun rules identity origin chainGeneration staking validators blocks = some trace →
    ∀ index < blocks.length, ∃ b, trace[index]? = some b ∧
      nodeRun rules identity origin chainGeneration b.staking b.validators
        (blocks.drop (index + 1)) = some (trace.drop (index + 1))
  | [], _, _, _, _, _, absent => absurd absent (Nat.not_lt_zero _)
  | block :: rest, staking, validators, trace, ran, index, inRange => by
    simp only [nodeRun, Option.bind_eq_bind, Option.pure_def] at ran
    obtain ⟨result, -, ran⟩ := Option.bind_eq_some_iff.mp ran
    obtain ⟨next, -, ran⟩ := Option.bind_eq_some_iff.mp ran
    obtain ⟨later, ranLater, equal⟩ := Option.bind_eq_some_iff.mp ran
    cases Option.some.inj equal
    cases index with
    | zero => exact ⟨_, rfl, ranLater⟩
    | succ index =>
      simpa using nodeRun_resumes ranLater index (by simpa using inRange)

/-- The sets a light client accepts at a landed block s more than two blocks above the generation's
start o hold exactly the members of the 4.3 sets that sign s − 2, s − 1 and s, read over the landed
post-states (DATA-5.4-1, DATA-5.4-3a, SYNC-9.1-5). The trusted hash is that block's Comet hash; a
landed checkpoint is such a block. `suppliedBinds` extends `setHashBinds` to the three sets the
peers supply. The light client does not run 4.3's valid-set check on them, so the hash of a set the
run reads has to exclude each of them that differs from it. The other premises are those of
`landed_run_covered`. -/
theorem start_sets_are_4_3 {rules : BoundaryRules} {verify : VerifyVote} {chainId : String}
    {origin : GenerationOrigin} {originKeys : List Hash} {start : Segment} {run : List Segment}
    {sets : BootstrapSets}
    (setHashBinds : rules.SetHashBinds (setsRead rules origin originKeys (start :: run)))
    (suppliedBinds : ∀ members, setsRead rules origin originKeys (start :: run) members →
      validMembers rules.committee members = true →
      ∀ supplied ∈ [sets.last, sets.current, sets.next],
        rules.hashValidatorSet members = rules.hashValidatorSet supplied → members.Perm supplied)
    (postStateOpening : ∀ seg ∈ start :: run, ∀ last ∈ seg.blocks.getLast?,
      rules.openParentDecision last.header.height last.elHash = some last.input)
    (fromOrigin : start.checkpoint.height = origin.height)
    (chained : consecutive (start :: run) = true)
    (accepted : ∀ seg ∈ start :: run,
      acceptSegment rules verify chainId origin originKeys seg = true)
    {blk : SegmentBlock} (landed : blk ∈ (start :: run).flatMap Segment.blocks)
    (aboveOrigin : origin.height + 2 < blk.header.height)
    (clientAccepts : lightClientAccepts rules blk.header.height blk.cometHash sets = true) :
    Option.Rel List.Perm (signingSet rules.committee origin originKeys
        (landedInput ((start :: run).flatMap Segment.blocks)) (blk.header.height - 2))
          (some sets.last) ∧
      Option.Rel List.Perm (signingSet rules.committee origin originKeys
        (landedInput ((start :: run).flatMap Segment.blocks)) (blk.header.height - 1))
          (some sets.current) ∧
      Option.Rel List.Perm (signingSet rules.committee origin originKeys
        (landedInput ((start :: run).flatMap Segment.blocks)) blk.header.height)
          (some sets.next) := by
  have chain := LandingSegment.landed_run_chain setHashBinds postStateOpening fromOrigin chained
    accepted
  obtain ⟨index, inRange, rfl⟩ := List.mem_iff_getElem.mp landed
  obtain ⟨-, nextHash, header, linked, -, lastHash, currentHash⟩ :=
    (lightClientAccepts_iff (chain index inRange).2.1).mp clientAccepts
  obtain ⟨below, belowLanded, height, reached⟩ := landed_ancestors chain landed 2 (by omega)
  cases reached.symm.trans linked
  have covered := fun {blk : SegmentBlock} (member : blk ∈ (start :: run).flatMap Segment.blocks) ↦
    (LandingSegment.landed_run_covered setHashBinds postStateOpening fromOrigin chained accepted member).1
  -- A header hash that equals the hash of a supplied set gives that set the 4.3 members.
  have signs : ∀ {at_ hash members supplied},
      signingSet rules.committee origin originKeys
        (landedInput ((start :: run).flatMap Segment.blocks)) at_ = some members →
      hash = rules.hashValidatorSet members → hash = rules.hashValidatorSet supplied →
      supplied ∈ [sets.last, sets.current, sets.next] →
      Option.Rel List.Perm (signingSet rules.committee origin originKeys
        (landedInput ((start :: run).flatMap Segment.blocks)) at_) (some supplied) := by
    intro at_ hash members supplied decided commits given listed
    rw [decided]
    exact .some (suppliedBinds _ (LandingSegment.landed_sets_read setHashBinds postStateOpening
      fromOrigin chained accepted decided) (PerBlockCommittee.signingSet_valid decided) _ listed
      (commits.symm.trans given))
  obtain ⟨last, current, lastAt, currentAt, lastCommits, currentCommits⟩ := covered belowLanded
  obtain ⟨next, -, nextAt, -, nextCommits, -⟩ := covered landed
  rw [← height, Nat.add_sub_cancel, show below.header.height + 2 - 1 = below.header.height + 1 by
    omega, height]
  exact ⟨signs lastAt lastCommits lastHash (by simp),
    signs currentAt currentCommits currentHash (by simp), signs nextAt nextCommits nextHash (by simp)⟩

/-- A node that starts from a landed checkpoint s is the full node from s − 2 on (DATA-5.4-1,
DATA-5.4-2a, DATA-5.4-3a). Take a full node's run from the generation's genesis over
`before ++ after`, where `before` ends at s − 2, whose post-states carry the decision words of the
landed blocks. The state the bootstrap writes from accepted sets is the full node's validator state
after s − 2. From that state and the full node's staking state after s − 2, the run over `after` is
the rest of the full node's run: from s − 1 on, both hold the same validator sets, read the same
miss-bitmap inputs and reach the same post-states. The other premises are those of
`start_sets_are_4_3` and `node_signs_landed`. -/
theorem started_node_agrees {rules : BoundaryRules} {verify : VerifyVote} {chainId : String}
    {identity : ValidatorIdentity} {origin : GenerationOrigin} {originKeys : List Hash}
    {chainGeneration : Nat} {staking : L2Staking.State} {genesis : CommitState}
    {before after : List NodeRun.BlockInput} {trace : List NodeBlock} {start : Segment}
    {run : List Segment} {sets : BootstrapSets}
    (identityLossless : lossless identity
      (signingKeys rules.committee origin originKeys (nodeInput trace)))
    (started : genesisValidators rules.committee identity origin originKeys = some genesis)
    (ran : nodeRun rules.committee identity origin chainGeneration staking genesis
      (before ++ after) = some trace)
    (setHashBinds : rules.SetHashBinds (setsRead rules origin originKeys (start :: run)))
    (suppliedBinds : ∀ members, setsRead rules origin originKeys (start :: run) members →
      validMembers rules.committee members = true →
      ∀ supplied ∈ [sets.last, sets.current, sets.next],
        rules.hashValidatorSet members = rules.hashValidatorSet supplied → members.Perm supplied)
    (postStateOpening : ∀ seg ∈ start :: run, ∀ last ∈ seg.blocks.getLast?,
      rules.openParentDecision last.header.height last.elHash = some last.input)
    (fromOrigin : start.checkpoint.height = origin.height)
    (chained : consecutive (start :: run) = true)
    (accepted : ∀ seg ∈ start :: run,
      acceptSegment rules verify chainId origin originKeys seg = true)
    (sameExecution : ∀ b ∈ (start :: run).flatMap Segment.blocks,
      nodeInput trace b.header.height = some b.input)
    {blk : SegmentBlock} (landed : blk ∈ (start :: run).flatMap Segment.blocks)
    (aboveOrigin : origin.height + 2 < blk.header.height)
    (startsAt : origin.height + before.length + 2 = blk.header.height)
    (clientAccepts : lightClientAccepts rules blk.header.height blk.cometHash sets = true) :
    ∃ b, trace[before.length - 1]? = some b ∧
      b.validators = startState identity blk.header.height sets ∧
      nodeRun rules.committee identity origin chainGeneration b.staking
        (startState identity blk.header.height sets) after = some (trace.drop before.length) := by
  have chain := LandingSegment.landed_run_chain setHashBinds postStateOpening fromOrigin chained
    accepted
  obtain ⟨lastSet, currentSet, nextSet⟩ := start_sets_are_4_3 setHashBinds suppliedBinds postStateOpening
    fromOrigin chained accepted landed aboveOrigin clientAccepts
  -- The full node's own set for a height of the start gives the CometBFT list the start writes.
  have onNode : ∀ {steps members node}, steps ≤ 2 →
      Option.Rel List.Perm (signingSet rules.committee origin originKeys
        (landedInput ((start :: run).flatMap Segment.blocks)) (blk.header.height - steps))
          (some members) →
      signingSet rules.committee origin originKeys (nodeInput trace) (blk.header.height - steps) =
        some node →
      ValidatorState.ordered (identity.validators node) =
        ValidatorState.ordered (identity.validators members) := by
    intro steps members node small decided nodeAt
    obtain ⟨below, belowLanded, height, -⟩ := landed_ancestors chain landed steps (by omega)
    obtain ⟨others, guestSet, nodeSet, -⟩ := NodeRun.node_signs_landed identityLossless started ran
      setHashBinds postStateOpening fromOrigin chained accepted sameExecution belowLanded
    rw [← height, Nat.add_sub_cancel] at decided nodeAt
    rw [nodeAt] at nodeSet
    cases nodeSet
    rw [guestSet] at decided
    cases decided with | some same =>
    exact (NodeRun.ordered_validators_perm
      (fun key other listed otherListed ↦ identityLossless key other ⟨_, _, nodeAt, listed⟩
        ⟨_, _, nodeAt, otherListed⟩)
      (PerBlockCommittee.signingSet_valid nodeAt) same.symm).symm
  obtain ⟨b, found, resumed⟩ := nodeRun_resumes ran (before.length - 1)
    (by rw [List.length_append]; omega)
  rw [show before.length - 1 + 1 = before.length by omega, List.drop_left] at resumed
  have reached : b.validators ∈ genesis :: trace.map NodeBlock.validators :=
    List.mem_cons_of_mem _ (List.mem_map_of_mem (List.mem_of_getElem? found))
  have height : b.validators.height = blk.header.height - 2 := by
    have heights := congrArg (·[before.length - 1 + 1]?)
      (NodeRun.node_signs_4_3 identityLossless started ran).1
    have inRange := (List.getElem?_eq_some_iff.mp found).1
    simp only [List.map_cons, List.getElem?_cons_succ, List.getElem?_map, found, Option.map_some,
      List.getElem?_range' (show before.length - 1 + 1 < trace.length + 1 by omega),
      Option.some.injEq] at heights
    omega
  obtain ⟨⟨current, currentAt, sameCurrent⟩, ⟨next, nextAt, sameNext⟩, lastAt⟩ :=
    NodeRun.node_state_holds_4_3 identityLossless started ran reached
  obtain ⟨last, lastAt, sameLast⟩ := lastAt (by omega)
  rw [height] at currentAt nextAt lastAt
  rw [show blk.header.height - 2 + 1 = blk.header.height - 1 by omega] at currentAt
  rw [show blk.header.height - 2 + 2 = blk.header.height by omega] at nextAt
  have same : b.validators = startState identity blk.header.height sets := by
    rw [startState, ← onNode (steps := 2) (by omega) lastSet lastAt,
      ← onNode (steps := 1) (by omega) currentSet currentAt,
      ← onNode (steps := 0) (by omega) nextSet nextAt, ← height, ← sameCurrent, ← sameNext,
      ← sameLast]
  exact ⟨b, found, same, same ▸ resumed⟩

/-- Every checkpoint that back-pressure lets a block after the start prove lies in the header window
of a start at s: with q at or above the generation's start o and a block height of at least s − 1,
q is at least max(o, s − U − 1) (DATA-5.4-4). -/
theorem start_window_covers_checkpoint {unsettled checkpoint height origin s : Nat}
    (afterOrigin : origin ≤ checkpoint)
    (allowed : L2StakingProtocol.withinUnsettled unsettled checkpoint height = true)
    (afterStart : s - 1 ≤ height) :
    max origin (s - unsettled - 1) ≤ checkpoint := by
  have bound := L2StakingProtocol.bound_caps_unsettled _ _ _ allowed
  omega

end Etna.Design.CheckpointStart
