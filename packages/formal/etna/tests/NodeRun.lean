import EtnaProofs.CheckpointStart

namespace Etna.Design.NodeRun.Tests

open PerBlockCommittee (Anchor GenerationOrigin Member Rules Snapshot SnapshotSeat compressedKey
  decision fallback packSnapshotSeat signingSet validKey validMembers)
open PerBlockGuest (BoundaryRules Commit VerifyVote)
open LandingSegment (Segment SegmentBlock acceptSegment consecutive)
open L2StakingProtocol (BlockStartInput StakingCallOutcome ValidatorIdentity advanceValidators
  genesisValidators)
open ValidatorState (CommitState)
open CheckpointStart

/-- Valid keys have prefix 2 and an x below 2^160, so x serves as key label and address. -/
private def rules : Rules where
  validPoint := fun key ↦ key / limit256 == 2 && key % limit256 < 2^160
  hashFallbackKeys := fun keys ↦ (keys.map (· % limit256)).sum

private def identity : ValidatorIdentity where
  keyId := (· % limit256)
  address := (· % limit256)

private theorem recompose {key : Hash} (keyPrefix : key / limit256 = 2) :
    key = limit256 * 2 + key % limit256 := by
  rw [← keyPrefix]
  exact (Nat.div_add_mod key limit256).symm

/-- The fixture satisfies the node theorems' lossless premise. -/
private theorem identity_lossless : lossless rules identity := by
  intro key other valid otherValid
  simp only [validKey, rules, Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq] at valid otherValid
  obtain ⟨-, keyPrefix, small⟩ := valid
  obtain ⟨-, otherPrefix, -⟩ := otherValid
  have injective : key % limit256 = other % limit256 → key = other := fun same ↦ by
    rw [recompose keyPrefix, recompose otherPrefix, same]
  exact ⟨Nat.mod_lt _ (Nat.two_pow_pos 256), small, injective, injective⟩

private def key (x : Nat) : Hash := compressedKey 2 x

private def floor : Nat := 10^27 / 4
private def config : L2Staking.Config :=
  ⟨4, floor, floor, 3, 9, 1000, 302529, 100, 21, 20, 1000, 0⟩
private def adapters : L2Staking.Adapters := ⟨fun _ _ _ ↦ true, fun _ _ _ ↦ none, fun _ ↦ true⟩

private def bytesBE (width value : Nat) : List UInt8 :=
  (List.range width).reverse.map fun i ↦ UInt8.ofNat (value / 256 ^ i)

/-- The 29-byte header field of ENC-A-10, with anchor number 20. -/
private def extraData (generation missBitmap : Nat) : List UInt8 :=
  100 :: bytesBE 6 generation ++ bytesBE 6 20 ++ bytesBE 16 missBitmap

private def originKeys : List Hash := [key 5]
private def anchorKeys : List Hash := [key 2]
private def origin : GenerationOrigin :=
  ⟨100, 20, 200, rules.hashFallbackKeys originKeys, ⟨1152⟩⟩
private def anchor : Anchor := ⟨floor, rules.hashFallbackKeys anchorKeys⟩

/-- Keys 3, 1, 2 and 4 bond 3, 1, 2 and 1 voting-power units, in that seat order. -/
private def stakingState : L2Staking.State :=
  (([(3, 3), (1, 1), (2, 2), (4, 1)] : List (Nat × Nat)).foldlM (fun staking (x, units) ↦ do
    let result ← L2Staking.execute staking adapters ⟨100, 200, x, false⟩
      (.register ⟨x, 2, x⟩ (units * floor) 0)
    return result.state) (L2Staking.State.empty config)).getD (L2Staking.State.empty config)

/-- A block start whose parent commit has `signers` commit flags and no miss. -/
private def startBlock (call : StakingCallOutcome) (signers : Nat) : BlockStartInput :=
  ⟨extraData 0 0, anchor, anchorKeys, List.replicate signers PerBlockCommittee.commitFlag, call⟩

-- Blocks 101 through 106. The call at 103 reverts, so its stale snapshot hands 105 to the
-- anchor's fallback key; the applied call at 104 returns 106 to the candidate.
private def blocks : List BlockStartInput :=
  [startBlock .applied 0, startBlock .applied 1, startBlock .reverted 1, startBlock .applied 4,
    startBlock .applied 4, startBlock .applied 1]

private def genesisState : CommitState :=
  (genesisValidators rules identity origin originKeys).getD default
private def run : List NodeBlock :=
  (nodeRun rules identity origin 0 stakingState genesisState blocks).getD []

private theorem started : genesisValidators rules identity origin originKeys = some genesisState :=
  by decide +kernel
private theorem ran : nodeRun rules identity origin 0 stakingState genesisState blocks = some run :=
  by decide +kernel

private def states : List CommitState := genesisState :: run.map NodeBlock.validators

/-- The height each state's current set signs, that set's keys and powers, and 4.3's. -/
private def signs (s : CommitState) : Nat × List (Hash × Nat) × Option (List (Hash × Nat)) :=
  (s.height + 1, cometWeights s.current,
    (signingSet rules origin originKeys (nodeInput run) (s.height + 1)).map (weights identity))

-- The origin key signs 101 and 102 at power 1. The candidate signs 103 and 104, the anchor's
-- fallback key 105, and the candidate again 106 and 107. CometBFT orders each set by power,
-- 4.3 by seat; the keys and powers agree at every height.
example : states.map signs =
    [(101, [(5, 1)], some [(5, 1)]), (102, [(5, 1)], some [(5, 1)]),
      (103, [(3, 3), (2, 2), (1, 1), (4, 1)], some [(3, 3), (1, 1), (2, 2), (4, 1)]),
      (104, [(3, 3), (2, 2), (1, 1), (4, 1)], some [(3, 3), (1, 1), (2, 2), (4, 1)]),
      (105, [(2, 1)], some [(2, 1)]),
      (106, [(3, 3), (2, 2), (1, 1), (4, 1)], some [(3, 3), (1, 1), (2, 2), (4, 1)]),
      (107, [(3, 3), (2, 2), (1, 1), (4, 1)], some [(3, 3), (1, 1), (2, 2), (4, 1)])] := by
  decide +kernel

-- The premises of the node theorems hold for this run, so they apply to it.
example : ∃ genesis, genesisValidators rules identity origin originKeys = some genesis ∧
    genesis.height = origin.height ∧
    (cometWeights genesis.current).Perm (weights identity [⟨key 5, 1⟩]) ∧
    (cometWeights genesis.next).Perm (weights identity [⟨key 5, 1⟩]) :=
  node_genesis_accepted identity_lossless (by decide)

example : states.map CommitState.height = List.range' origin.height (run.length + 1) ∧
    ∀ height, origin.height < height → height ≤ origin.height + run.length + 1 →
      ∃ s ∈ states, s.height + 1 = height ∧
        ∃ members, signingSet rules origin originKeys (nodeInput run) height = some members ∧
          (cometWeights s.current).Perm (weights identity members) :=
  node_signs_4_3 identity_lossless started ran

-- 4.3's valid-set predicate rejects a repeated key, a zero power, a 129th member and a power
-- sum above MAX, and accepts the sets one step inside each bound.
private def members (count : Nat) : List Member :=
  (List.range count).map fun x ↦ ⟨key (x + 1), 1⟩
example : validMembers rules [⟨key 1, 1⟩, ⟨key 1, 2⟩] = false ∧
    validMembers rules [⟨key 1, 0⟩] = false ∧
    validMembers rules (members 129) = false ∧ validMembers rules (members 128) = true ∧
    validMembers rules [⟨key 1, PerBlockCommittee.maxPower⟩, ⟨key 2, 1⟩] = false ∧
    validMembers rules [⟨key 1, PerBlockCommittee.maxPower - 1⟩, ⟨key 2, 1⟩] = true := by
  decide +kernel

-- A fresh, funded candidate with a repeated key, a zero power or a sum above MAX is not
-- usable, so the decision opens the anchor's fallback keys. 128 seats cannot hold a 129th
-- member.
private def snapshotOf (seats : List SnapshotSeat) : Snapshot :=
  ⟨101, floor, seats ++ List.replicate (128 - seats.length) default⟩
example : decision rules 101 (snapshotOf [packSnapshotSeat 2 1 1, packSnapshotSeat 2 1 2])
      anchor anchorKeys = some [⟨key 2, 1⟩] ∧
    decision rules 101 (snapshotOf [packSnapshotSeat 2 1 0]) anchor anchorKeys =
      some [⟨key 2, 1⟩] ∧
    decision rules 101
      (snapshotOf [packSnapshotSeat 2 1 PerBlockCommittee.maxPower, packSnapshotSeat 2 3 1])
      anchor anchorKeys = some [⟨key 2, 1⟩] ∧
    decision rules 101 (snapshotOf [packSnapshotSeat 2 1 1]) anchor anchorKeys =
      some [⟨key 1, 1⟩] := by
  decide +kernel

-- Stock CometBFT halts on the update list of a target with a repeated key, a zero power or a
-- sum above MAX. It accepts 129 members, so only 4.3's valid-set check keeps them out.
example : (advanceValidators identity genesisState [⟨key 1, 1⟩, ⟨key 1, 2⟩]).isNone = true ∧
    (advanceValidators identity genesisState [⟨key 1, 0⟩]).isNone = true ∧
    (advanceValidators identity genesisState
      [⟨key 1, PerBlockCommittee.maxPower⟩, ⟨key 2, 1⟩]).isNone = true ∧
    (advanceValidators identity genesisState (members 129)).isSome = true := by
  decide +kernel

-- FinalizeBlock's list from the set for H + 1 to the set for H + 2 returns a key that leaves
-- at power 0 and a new key or a changed power at its new power, and omits an unchanged key.
-- An unchanged set gives the empty list.
example : ValidatorState.changesFor (identity.validators [⟨key 1, 1⟩, ⟨key 2, 2⟩, ⟨key 3, 3⟩])
      (identity.validators [⟨key 2, 4⟩, ⟨key 1, 1⟩, ⟨key 6, 5⟩]) =
      [⟨2, 2, 4⟩, ⟨6, 6, 5⟩, ⟨3, 3, 0⟩] ∧
    ValidatorState.changesFor (identity.validators [⟨key 1, 1⟩, ⟨key 2, 2⟩])
      (identity.validators [⟨key 2, 2⟩, ⟨key 1, 1⟩]) = [] := by
  decide +kernel

-- A valid target that shares no key with the scheduled set replaces it whole at H + 2 and
-- leaves the set for H + 1 alone.
private def replacement : List Member := [⟨key 9, 7⟩, ⟨key 8, 3⟩]
example : (advanceValidators identity genesisState replacement).map
      (fun next ↦ (next.height, cometWeights next.current, cometWeights next.next)) =
    some (101, [(5, 1)], [(9, 7), (8, 3)]) := by decide +kernel

example : ∃ next, advanceValidators identity genesisState replacement = some next ∧
    next.height = genesisState.height + 1 ∧ next.current = genesisState.next ∧
    (cometWeights next.next).Perm (weights identity replacement) :=
  node_update_accepted identity_lossless started ran List.mem_cons_self (by decide)

private def encodeSet : List Member → Hash
  | [] => 0
  | member :: rest => member.key + 4 * 2^256 * (member.power + 2^61 * encodeSet rest)

/-- An injective encoding of the lists whose keys and powers fit it, standing in for the stock
validator-set hash. Every valid set fits, and every other list hashes to 0. -/
private def setHash (members : List Member) : Hash :=
  if ∀ member ∈ members, member.key < (4 * 2^256) ∧ 0 < member.power ∧ member.power < 2^61 then
    1 + encodeSet members
  else 0

private theorem power_le_sum : ∀ {members : List Member} {member : Member},
    member ∈ members → member.power ≤ (members.map Member.power).sum
  | [], _, absent => nomatch absent
  | head :: rest, member, listed => by
    simp only [List.map_cons, List.sum_cons]
    rcases List.mem_cons.mp listed with same | inRest
    · rw [same]; omega
    · have := power_le_sum inRest; omega

private theorem valid_bounded {members : List Member}
    (valid : validMembers rules members = true) :
    ∀ member ∈ members, member.key < (4 * 2^256) ∧ 0 < member.power ∧ member.power < 2^61 := by
  simp only [validMembers, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true] at valid
  intro member listed
  have own := valid.2 member listed
  simp only [validKey, rules, Bool.and_eq_true, bne_iff_ne, ne_eq, beq_iff_eq,
    decide_eq_true_eq] at own
  obtain ⟨nonzero, -, keyPrefix, -⟩ := own
  have bounded : member.key / limit256 < 4 := by rw [keyPrefix]; decide
  refine ⟨Nat.mul_comm 4 _ ▸ (Nat.div_lt_iff_lt_mul (Nat.two_pow_pos 256)).mp bounded,
    Nat.pos_of_ne_zero nonzero, Nat.lt_of_le_of_lt
      (Nat.le_trans (power_le_sum listed) valid.1.2.2.2) (by decide)⟩

/-- Equal numbers written as `low + base * high` with each `low` below `base` have equal parts. -/
private theorem digits {low other high otherHigh base : Nat} (lowBound : low < base)
    (otherBound : other < base) (same : low + base * high = other + base * otherHigh) :
    low = other ∧ high = otherHigh := by
  have pos : 0 < base := Nat.lt_of_le_of_lt (Nat.zero_le _) lowBound
  have mod := congrArg (· % base) same
  have div := congrArg (· / base) same
  simp only [Nat.add_mul_mod_self_left, Nat.mod_eq_of_lt lowBound, Nat.mod_eq_of_lt otherBound]
    at mod
  simp only [Nat.add_mul_div_left _ _ pos, Nat.div_eq_of_lt lowBound,
    Nat.div_eq_of_lt otherBound, Nat.zero_add] at div
  exact ⟨mod, div⟩

private theorem encodeSet_injective : ∀ {members others : List Member},
    (∀ member ∈ members, member.key < (4 * 2^256) ∧ 0 < member.power ∧ member.power < 2^61) →
    (∀ member ∈ others, member.key < (4 * 2^256) ∧ 0 < member.power ∧ member.power < 2^61) →
    encodeSet members = encodeSet others → members = others
  | [], [], _, _, _ => rfl
  | [], other :: _, _, bounds, same => by
    have bound := bounds other List.mem_cons_self
    have parts := digits (base := (4 * 2^256)) (high := 0)
      (Nat.mul_pos (by decide) (Nat.two_pow_pos 256)) bound.1 same
    have powers := digits (base := 2^61) (high := 0) (Nat.two_pow_pos 61) bound.2.2 parts.2
    exact absurd powers.1 (Nat.ne_of_lt bound.2.1)
  | member :: _, [], bounds, _, same => by
    have bound := bounds member List.mem_cons_self
    have parts := digits (otherHigh := 0) bound.1
      (Nat.mul_pos (by decide) (Nat.two_pow_pos 256)) same
    have powers := digits (otherHigh := 0) bound.2.2 (Nat.two_pow_pos 61) parts.2
    exact absurd powers.1 (Nat.ne_of_gt bound.2.1)
  | ⟨_, _⟩ :: _, ⟨_, _⟩ :: _, bounds, otherBounds, same => by
    have own := bounds _ List.mem_cons_self
    have other := otherBounds _ List.mem_cons_self
    have parts := digits own.1 other.1 same
    have powers := digits own.2.2 other.2.2 parts.2
    dsimp only at parts powers
    rw [parts.1, powers.1, encodeSet_injective
      (fun m listed ↦ bounds m (List.mem_cons_of_mem _ listed))
      (fun m listed ↦ otherBounds m (List.mem_cons_of_mem _ listed)) powers.2]

/-- The fixture hash satisfies the light client's cryptographic premise. -/
private theorem setHash_binding (members others : List Member)
    (valid : validMembers rules members = true) (same : setHash members = setHash others) :
    members = others := by
  unfold setHash at same
  rw [ite_eq_left (valid_bounded valid)] at same
  split at same
  next bounded => exact encodeSet_injective (valid_bounded valid) bounded (Nat.add_left_cancel same)
  next => exact absurd same (Nat.ne_of_gt (Nat.add_pos_left Nat.one_pos _))

private def chainId := "etna-generation-0"
private def verify : VerifyVote := fun domain vote ↦ domain == chainId && vote.signature == [38]

/-- A commit for block `height`, Comet hash 700 + height, signed by every key in `keys`. -/
private def commitBy (keys : List Hash) (height : Nat) : Commit :=
  ⟨height, 0, ⟨700 + height, 1, 900⟩,
    keys.map fun signer ↦ ⟨signer, 2, height, 0, some ⟨700 + height, 1, 900⟩, 92, [38]⟩⟩

/-- The node's 4.3 set at `height`, over the run's own post-states. -/
private def nodeSet (height : Nat) : List Member :=
  (signingSet rules origin originKeys (nodeInput run) height).getD []

/-- The landed block for a node block at H: Comet hash 700 + H, EL hash 600 + H, a header
committing the node's sets for H and H + 1, the node's post-state words and a commit by every
member of H's set. -/
private def landedBlock (b : NodeBlock) : SegmentBlock :=
  let height := b.validators.height
  ⟨700 + height, 600 + height,
    ⟨height, if height = origin.height + 1 then none else some (700 + height - 1),
      setHash (nodeSet height), setHash (nodeSet (height + 1))⟩,
    b.input, some (commitBy ((nodeSet height).map Member.key) height)⟩

private def landed : List SegmentBlock := run.map landedBlock

/-- Headers open at their hashes; the post-state opening returns each block's own words. -/
private def guestRules : BoundaryRules :=
  ⟨rules, fun hash ↦ (landed.find? (·.cometHash == hash)).map (·.header),
    fun height hash ↦
      (landed.find? fun blk ↦ blk.header.height == height && blk.elHash == hash).map (·.input),
    setHash⟩

/-- One landing over (100,106] of the node's blocks. -/
private def landing : Segment := ⟨⟨100, 0, 0⟩, ⟨[], []⟩, landed⟩

-- The guest accepts the landing of the node's own blocks.
private theorem landingAccepted : ∀ seg ∈ [landing],
    acceptSegment guestRules verify chainId origin originKeys seg = true := by
  decide +kernel

private theorem opensLanded : ∀ blk ∈ landed,
    guestRules.openParentDecision blk.header.height blk.elHash = some blk.input := by
  decide +kernel

private theorem terminalOpens : ∀ seg ∈ [landing], ∀ last ∈ seg.blocks.getLast?,
    guestRules.openParentDecision last.header.height last.elHash = some last.input := by
  intro seg listed last isLast
  rw [List.mem_singleton] at listed
  subst listed
  exact opensLanded last (List.mem_of_getLast? isLast)

private theorem sameExecution : ∀ blk ∈ [landing].flatMap Segment.blocks,
    nodeInput run blk.header.height = some blk.input := by
  decide +kernel

-- Every premise of node_signs_landed holds, so at each landed height the guest's set is the
-- node's 4.3 set and the CometBFT set the node signed with has its keys and powers.
example : ∀ blk ∈ [landing].flatMap Segment.blocks, ∃ members,
    signingSet rules origin originKeys
        (LandingSegment.landedInput ([landing].flatMap Segment.blocks)) blk.header.height =
      some members ∧
    signingSet rules origin originKeys (nodeInput run) blk.header.height = some members ∧
    ∃ s ∈ states, s.height + 1 = blk.header.height ∧
      (cometWeights s.current).Perm (weights identity members) :=
  fun _ listed ↦ node_signs_landed (verify := verify) (chainId := chainId)
    identity_lossless started ran (fun _ _ valid _ ↦ setHash_binding _ _ valid) terminalOpens rfl
    (by decide) landingAccepted sameExecution listed

/-- The node's own sets for s − 2, s − 1 and s. -/
private def setsAt (s : Nat) : BootstrapSets := ⟨nodeSet (s - 2), nodeSet (s - 1), nodeSet s⟩

private theorem clientAccepts : ∀ blk ∈ [landing].flatMap Segment.blocks,
    102 < blk.header.height → lightClientAccepts guestRules blk.header.height blk.cometHash
      (setsAt blk.header.height) = true := by
  decide +kernel

private theorem prefixLength : ∀ blk ∈ [landing].flatMap Segment.blocks,
    102 < blk.header.height → 100 + (blocks.take (blk.header.height - 102)).length + 2 =
      blk.header.height := by
  decide +kernel

-- Every premise of started_node_agrees holds for a start at each landed height above o + 2 = 102.
example : ∀ blk ∈ [landing].flatMap Segment.blocks, 102 < blk.header.height →
    let before := blocks.take (blk.header.height - 102)
    ∃ b, run[before.length - 1]? = some b ∧
      b.validators = startState identity blk.header.height (setsAt blk.header.height) ∧
      nodeRun rules identity origin 0 b.staking
        (startState identity blk.header.height (setsAt blk.header.height))
        (blocks.drop (blk.header.height - 102)) = some (run.drop before.length) :=
  fun blk listed above ↦ started_node_agrees (rules := guestRules) (verify := verify)
    (chainId := chainId) identity_lossless started
    ((List.take_append_drop _ blocks).symm ▸ ran) setHash_binding terminalOpens rfl (by decide)
    landingAccepted sameExecution listed above (prefixLength blk listed above)
    (clientAccepts blk listed above)

-- At s = 104 the start is the full node's state after 102. The client refuses the sets of the state
-- after 103, one block late; run all the same, they do not give the full node's blocks from 103 on.
example : startState identity 104 (setsAt 104) = (states.drop 2).headD default ∧
    startState identity 104 (setsAt 105) ≠ (states.drop 2).headD default ∧
    lightClientAccepts guestRules 104 804 (setsAt 105) = false ∧
    ((run.drop 1).head?.bind fun b ↦ nodeRun rules identity origin 0 b.staking
      (startState identity 104 (setsAt 105)) (blocks.drop 2)) ≠ some (run.drop 2) := by
  decide +kernel

-- The client refuses a changed power, a missing member and another height's set, and a trusted
-- hash that is another block's or opens no header.
example : lightClientAccepts guestRules 104 804
      { setsAt 104 with next := (nodeSet 104).map ({ · with power := 1 }) } = false ∧
    lightClientAccepts guestRules 104 804
      { setsAt 104 with current := (nodeSet 103).tail } = false ∧
    lightClientAccepts guestRules 104 804 { setsAt 104 with last := nodeSet 103 } = false ∧
    lightClientAccepts guestRules 104 803 (setsAt 104) = false ∧
    lightClientAccepts guestRules 104 0 (setsAt 104) = false := by
  decide +kernel

-- At s = o + 2 no header commits a set for s − 2 = o, so the client refuses every set. That start
-- uses the genesis path.
example (sets : BootstrapSets) : lightClientAccepts guestRules 102 802 sets = false := by
  have unlinked : (guestRules.openCometHeader 802).bind
      (LandingSegment.followLinks guestRules · 2) = none := by decide +kernel
  simp [lightClientAccepts, unlinked]

-- The window's − 1 is needed. At U = 100, block s − 1 = 999 may prove checkpoint 899, which a
-- window from s − U = 900 leaves out.
example : max 0 (1000 - 100 - 1) ≤ 899 ∧ ¬ max 0 (1000 - 100) ≤ 899 :=
  ⟨start_window_covers_checkpoint (unsettled := 100) (height := 999) (by decide) (by decide)
    (by decide), by decide⟩

end Etna.Design.NodeRun.Tests
