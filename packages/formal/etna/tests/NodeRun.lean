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

set_option exponentiation.threshold 320

private def encodeLeaves : List (Nat × Nat) → Nat
  | [] => 0
  | (key, power) :: rest => key + 2^258 * (power + 2^61 * encodeLeaves rest)

/-- Injective on leaves that fit it. Leaves of a valid set fit, and any other list gives 0. -/
private def digest (leaves : List (Nat × Nat)) : Nat :=
  if ∀ leaf ∈ leaves, leaf.1 < 2^258 ∧ 0 < leaf.2 ∧ leaf.2 < 2^61 then 1 + encodeLeaves leaves else 0

private theorem encodeLeaves_injective : ∀ {leaves others : List (Nat × Nat)},
    (∀ leaf ∈ leaves, leaf.1 < 2^258 ∧ 0 < leaf.2 ∧ leaf.2 < 2^61) →
    (∀ leaf ∈ others, leaf.1 < 2^258 ∧ 0 < leaf.2 ∧ leaf.2 < 2^61) →
    encodeLeaves leaves = encodeLeaves others → leaves = others
  | [], [], _, _, _ => rfl
  | [], (_, _) :: _, _, bounds, same => by
    have := bounds _ List.mem_cons_self
    simp only [encodeLeaves] at same this
    omega
  | (_, _) :: _, [], bounds, _, same => by
    have := bounds _ List.mem_cons_self
    simp only [encodeLeaves] at same this
    omega
  | (key, power) :: rest, (other, otherPower) :: others, bounds, otherBounds, same => by
    have own := bounds _ List.mem_cons_self
    have others' := otherBounds _ List.mem_cons_self
    simp only [encodeLeaves] at same own others'
    have parts : key = other ∧ power = otherPower ∧ encodeLeaves rest = encodeLeaves others := by omega
    rw [parts.1, parts.2.1, encodeLeaves_injective
      (fun leaf listed ↦ bounds leaf (List.mem_cons_of_mem _ listed))
      (fun leaf listed ↦ otherBounds leaf (List.mem_cons_of_mem _ listed)) parts.2.2]

/-- `digest` is collision free on the leaves of valid sets, as `stock_hash_binds_sets` asks. -/
private theorem digest_collisionFree (leaves : List (Nat × Nat))
    (valid : ∀ leaf ∈ leaves, validKey rules leaf.1 = true ∧
      0 < leaf.2 ∧ leaf.2 ≤ PerBlockCommittee.maxPower)
    (other : List (Nat × Nat)) (same : digest leaves = digest other) : leaves = other := by
  have fits : ∀ leaf ∈ leaves, leaf.1 < 2^258 ∧ 0 < leaf.2 ∧ leaf.2 < 2^61 := by
    intro leaf listed
    obtain ⟨key, positive, bounded⟩ := valid leaf listed
    simp only [validKey, limit256, Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq] at key
    have keyPrefix : (leaf.1 : Nat) / 2^256 = 2 ∨ (leaf.1 : Nat) / 2^256 = 3 := key.1.1
    simp only [PerBlockCommittee.maxPower] at bounded
    omega
  unfold digest at same
  rw [ite_eq_left fits] at same
  split at same
  next bounded => exact encodeLeaves_injective fits bounded (Nat.add_left_cancel same)
  next => omega

/-- The stock validator-set hash, with `digest` in place of the Merkle root. -/
private def setHash (members : List Member) : Hash :=
  digest (stockLeaves identity.address members)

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

private theorem setHash_binds : ∀ members others, validMembers rules members = true →
    (setHash members = setHash others ↔ members.Perm others) :=
  stock_hash_binds_sets (rules := guestRules) (fun _ ↦ rfl) digest_collisionFree
    fun _ _ valid otherValid ↦ (identity_lossless _ _ valid otherValid).2.2.2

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
    identity_lossless started ran (fun _ _ valid _ ↦ setHash_binds _ _ valid) terminalOpens rfl
    (by decide) landingAccepted sameExecution listed

/-- `members` in the order CometBFT lists them. -/
private def cometOrder (members : List Member) : List Member :=
  (stockLeaves identity.address members).map fun leaf ↦ ⟨leaf.1, leaf.2⟩

-- 4.3 lists the sets for 103 and 104 in seat order and CometBFT lists them by power. A landing from
-- 103 that opens them in either order is accepted, and one that changes a power is not.
example :
    let accepted (current next : List Member) : Bool :=
      acceptSegment guestRules verify chainId origin originKeys
        ⟨⟨103, 703, 803⟩, ⟨current, next⟩, landed.drop 3⟩
    (nodeSet 103).map (·.key % limit256) = [3, 1, 2, 4] ∧
    (cometOrder (nodeSet 103)).map (·.key % limit256) = [3, 2, 1, 4] ∧
    accepted (nodeSet 103) (nodeSet 104) = true ∧
    accepted (cometOrder (nodeSet 103)) (cometOrder (nodeSet 104)) = true ∧
    accepted (nodeSet 103) ((nodeSet 104).map ({ · with power := 1 })) = false := by
  decide +kernel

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
    ((List.take_append_drop _ blocks).symm ▸ ran) setHash_binds terminalOpens rfl (by decide)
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
  have unlinked : ∀ header ∈ guestRules.openCometHeader 802,
      LandingSegment.followLinks guestRules header 2 = none := by decide +kernel
  cases opens : guestRules.openCometHeader 802 with
  | none => simp [lightClientAccepts, opens]
  | some header => simp [lightClientAccepts, opens, unlinked header opens]

/-- The fixture with other sets in the header at 103. -/
private def forged103 : BoundaryRules :=
  { guestRules with openCometHeader := fun hash ↦ (guestRules.openCometHeader hash).map fun header ↦
      if header.height = 103 then { header with validatorsHash := 0, nextValidatorsHash := 0 }
      else header }

-- At s = 104 the set for s − 1 = 103 comes from the header at 102, whatever the header at 103 says.
example : lightClientAccepts forged103 104 804 (setsAt 104) = true ∧
    lightClientAccepts forged103 104 804
      { setsAt 104 with current := (nodeSet 103).tail } = false := by
  decide +kernel

-- The window's − 1 is needed. At U = 100, block s − 1 = 999 may prove checkpoint 899, which a
-- window from s − U = 900 leaves out.
example : max 0 (1000 - 100 - 1) ≤ 899 ∧ ¬ max 0 (1000 - 100) ≤ 899 :=
  ⟨start_window_covers_checkpoint (unsettled := 100) (height := 999) (by decide) (by decide)
    (by decide), by decide⟩

end Etna.Design.NodeRun.Tests
