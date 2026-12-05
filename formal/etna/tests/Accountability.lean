import EtnaProofs.Accountability

namespace Etna.AccountabilityRegression
open Etna.Design Etna.Design.PerBlockCommittee Etna.Design.PerBlockGuest
  Etna.Design.LandingSegment Etna.Design.Accountability

set_option maxRecDepth 20000

/-! Conflicting landings. Two one-block landings from the origin at 40 land Comet hashes 741 and
742 at 41 under one header. The origin's key `a` signs both commits in round 0. -/

private def a : Hash := compressedKey 2 17
private def b : Hash := compressedKey 2 19

private def committeeRules : Rules :=
  ⟨fun _ ↦ true, fun keys ↦ if keys = [a] then 10 else 12⟩
private def origin : GenerationOrigin := ⟨40, 100, 200, 10, ⟨60, 1152⟩⟩
private def initial : List Member := [⟨a, 1⟩]
private def candidate : List Member := [⟨b, 3⟩]

/-- A fresh snapshot at 41 whose single seat is b with power 3. -/
private def fresh : DecisionInput :=
  ⟨⟨41, 120, packSnapshotSeat 2 19 3 :: List.replicate 127 default⟩, ⟨120, 12⟩, [b]⟩

/-- An injective encoding of valid sets, standing in for the stock validator-set hash. -/
private def setHash : List Member → Hash
  | [] => 0
  | member :: rest => member.key + 4 * 2^256 * (member.power + 2^61 * setHash rest)

private theorem power_le_sum : ∀ {members : List Member} {member : Member},
    member ∈ members → member.power ≤ (members.map Member.power).sum
  | [], _, absent => nomatch absent
  | head :: rest, member, listed => by
    simp only [List.map_cons, List.sum_cons]
    rcases List.mem_cons.mp listed with same | inRest
    · rw [same]; omega
    · have := power_le_sum inRest; omega

private theorem valid_bounded {members : List Member}
    (valid : validMembers committeeRules members = true) :
    ∀ member ∈ members, member.key < (4 * 2^256) ∧ 0 < member.power ∧ member.power < 2^61 := by
  simp only [validMembers, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true] at valid
  intro member listed
  have own := valid.2 member listed
  simp only [validKey, limit256, Bool.and_eq_true, bne_iff_ne, ne_eq, Bool.or_eq_true,
    beq_iff_eq] at own
  have keyPrefix : member.key / 2^256 < 4 := by
    rcases own.2.1.1 with keyPrefix | keyPrefix <;> rw [keyPrefix] <;> decide
  refine ⟨Nat.mul_comm 4 _ ▸ (Nat.div_lt_iff_lt_mul (Nat.two_pow_pos 256)).mp keyPrefix,
    Nat.pos_of_ne_zero own.1, Nat.lt_of_le_of_lt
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

private theorem setHash_injective_bounded : ∀ {members others : List Member},
    (∀ member ∈ members, member.key < (4 * 2^256) ∧ 0 < member.power ∧ member.power < 2^61) →
    (∀ member ∈ others, member.key < (4 * 2^256) ∧ 0 < member.power ∧ member.power < 2^61) →
    setHash members = setHash others → members = others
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
  | ⟨key, power⟩ :: rest, ⟨otherKey, otherPower⟩ :: others, bounds, otherBounds, same => by
    have own := bounds _ List.mem_cons_self
    have other := otherBounds _ List.mem_cons_self
    have parts := digits own.1 other.1 same
    have powers := digits own.2.2 other.2.2 parts.2
    dsimp only at parts powers
    rw [parts.1, powers.1, setHash_injective_bounded
      (fun m listed ↦ bounds m (List.mem_cons_of_mem _ listed))
      (fun m listed ↦ otherBounds m (List.mem_cons_of_mem _ listed)) powers.2]

/-- The fixture hash satisfies the cryptographic premise `setHashInjective`. -/
private theorem setHash_injective (members others : List Member)
    (valid : validMembers committeeRules members = true)
    (otherValid : validMembers committeeRules others = true)
    (same : setHash members = setHash others) : members = others :=
  setHash_injective_bounded (valid_bounded valid) (valid_bounded otherValid) same

private def chainId := "etna-generation-0"
private def verify : VerifyVote := fun domain vote ↦ domain == chainId && vote.signature == [38]

private def commitAt (key : Hash) (height round : Nat) (hash : Hash) : Commit :=
  ⟨height, round, ⟨hash, 1, 900⟩, [⟨key, 2, height, round, some ⟨hash, 1, 900⟩, 92, [38]⟩]⟩

private def header : CometHeader := ⟨41, none, setHash initial, setHash initial⟩
private def left : SegmentBlock := ⟨741, 641, header, fresh, some (commitAt a 41 0 741)⟩
private def right : SegmentBlock := ⟨742, 641, header, fresh, some (commitAt a 41 0 742)⟩
/-- `right` with its commit in round 1. -/
private def later : SegmentBlock := { right with commit := some (commitAt a 41 1 742) }

/-- Headers open at their hashes; the post-state opening returns each block's own input. -/
private def rules : BoundaryRules :=
  ⟨committeeRules, fun hash ↦ ([left, right].find? (·.cometHash == hash)).map (·.header),
    fun height hash ↦
      ([left, right].find? fun blk ↦ blk.header.height == height && blk.elHash == hash).map
        (·.input),
    setHash⟩

private def atOrigin (blocks : List SegmentBlock) : Segment := ⟨⟨40, 0, 0⟩, ⟨[], []⟩, blocks⟩

-- Each one-block landing is accepted on its own, the round-1 variant too.
example : acceptSegment rules verify chainId origin [a] (atOrigin [left]) = true ∧
    acceptSegment rules verify chainId origin [a] (atOrigin [right]) = true ∧
    acceptSegment rules verify chainId origin [a] (atOrigin [later]) = true := by decide +kernel

private theorem opens {blk : SegmentBlock} (known : blk.header = header ∧ blk.elHash = 641 ∧
    blk.input = fresh) :
    ∀ seg ∈ [atOrigin [blk]], ∀ last ∈ seg.blocks.getLast?,
      rules.openParentDecision last.header.height last.elHash = some last.input := by
  intro seg listed last isLast
  rw [List.mem_singleton] at listed
  subst listed
  obtain rfl : blk = last := Option.some.inj isLast
  rw [known.1, known.2.1, known.2.2]
  decide +kernel

private theorem conflict : ConflictAt [left] [right] 41 :=
  ⟨left, List.mem_singleton_self _, right, List.mem_singleton_self _, rfl, rfl, by decide⟩

-- Theorem 1 on the two commits: `a` is the whole set, and its votes are a same-round pair.
example : commonSigners verify chainId initial (commitAt a 41 0 741) (commitAt a 41 0 742) =
    initial := by decide +kernel
example : ∀ member ∈ commonSigners verify chainId initial (commitAt a 41 0 741)
      (commitAt a 41 0 742), member ∈ initial ∧ ∃ x ∈ (commitAt a 41 0 741).votes,
        ∃ y ∈ (commitAt a 41 0 742).votes, DoubleSign verify chainId member.key x y :=
  (same_round_double_sign (rules := committeeRules) (verify := verify) (chainId := chainId)
    (height := 41) (firstHash := 741) (secondHash := 742) (members := initial)
    (first := commitAt a 41 0 741) (second := commitAt a 41 0 742) (by decide +kernel)
    (by decide +kernel) rfl (by decide)).2

-- Theorem 2's premises hold together: two accepted runs from the origin conflict at 41.
example := conflicting_landings_implicate_third (verify := verify) (chainId := chainId)
  (origin := origin) (originKeys := [a]) (firstRun := []) (secondRun := []) setHash_injective
  (opens ⟨rfl, rfl, rfl⟩) (opens ⟨rfl, rfl, rfl⟩) rfl rfl rfl rfl (by decide +kernel)
  (by decide +kernel) rfl rfl conflict

-- The cross-round case: the same fork with the right commit in round 1. Theorem 2 still
-- attributes `a`, but the vote pair spans two rounds.
example := conflicting_landings_implicate_third (verify := verify) (chainId := chainId)
  (origin := origin) (originKeys := [a]) (firstRun := []) (secondRun := []) setHash_injective
  (opens ⟨rfl, rfl, rfl⟩) (opens ⟨rfl, rfl, rfl⟩) rfl rfl rfl rfl (by decide +kernel)
  (by decide +kernel) rfl rfl
  (⟨left, List.mem_singleton_self _, later, List.mem_singleton_self _, rfl, rfl, by decide⟩ :
    ConflictAt [left] [later] 41)

/-- The left run's sets: the origin's key at 41 and 42, the snapshot's candidate at 43. -/
private theorem leftSets (height : Nat) (members : List Member)
    (selected : signingSet committeeRules origin [a] (landedInput [left]) height =
      some members) : members = initial ∨ members = candidate := by
  unfold signingSet at selected
  split at selected
  · cases selected
  · split at selected
    · have opened : fallback committeeRules origin.fallbackKeysHash [a] = some initial := by
        decide +kernel
      rw [opened] at selected
      exact Or.inl (Option.some.inj selected).symm
    · obtain ⟨input, found, decided⟩ := Option.bind_eq_some_iff.mp selected
      by_cases at41 : height - 2 = 41
      · rw [at41] at found decided
        have only : landedInput [left] 41 = some fresh := by decide +kernel
        rw [only] at found
        cases Option.some.inj found
        have chosen : decision committeeRules 41 fresh.snapshot fresh.anchor fresh.fallbackKeys =
            some candidate := by decide +kernel
        rw [chosen] at decided
        exact Or.inr (Option.some.inj decided).symm
      · have none' : landedInput [left] (height - 2) = none := by
          simp only [landedInput, List.find?_cons, List.find?_nil]
          rw [show (left.header.height == height - 2) = false from
            beq_false_of_ne (Ne.symm at41)]
          rfl
        rw [none'] at found
        cases found

-- The corollary's premises hold together: a run agrees with itself when no member is
-- Byzantine, and the honesty premise is vacuous without a fork.
example : ∀ height, ¬ ConflictAt [left] [left] height :=
  accepted_landings_agree (verify := verify) (chainId := chainId) (origin := origin)
    (originKeys := [a]) (firstRun := []) (secondRun := []) setHash_injective
    (opens ⟨rfl, rfl, rfl⟩) (opens ⟨rfl, rfl, rfl⟩) rfl rfl rfl rfl (by decide +kernel)
    (by decide +kernel) rfl rfl (fun _ ↦ false)
    (fun height members selected ↦ by
      rcases leftSets height members selected with rfl | rfl <;> decide)
    (fun _ x y _ _ _ ⟨xIn, yIn, _, _, differ, _⟩ ↦ by
      rw [List.mem_singleton] at xIn yIn
      subst xIn yIn
      exact absurd rfl differ)

/-! Candidate signers. Three bonds register at 9, the block start at 10 records them, and
decision at 10 chooses that snapshot for 12. U = 3, EW = 2 and withdrawalDelay = 7 = 3 + 2 + 2,
so the last admissible report is at 10 + 2 + 3 + 2 - 1 = 16. -/

private def address (key : Hash) : Nat := key % 2^160

private def adapters : L2Staking.Adapters :=
  { registerOK := fun _ key _ ↦ decide (key.ckPrefix < 2^8 ∧
      key.ckAddr = address (compressedKey key.ckPrefix key.ckX))
    recoverVote := fun _ signature ↦ some signature
    transfersOK := fun _ ↦ true }

private def unit : Nat := 867361738
private def config : L2Staking.Config := ⟨3, unit, unit, 1, 1, 10000, 7, 1000, 99, 9, 2500⟩

private def registrations : List (Nat × L2Staking.Call) :=
  [(9, .transaction 109 1 (.register ⟨11, 2, 11⟩ (2 * unit) 0)),
   (9, .transaction 109 2 (.register ⟨12, 3, 12⟩ (3 * unit) 0)),
   (9, .transaction 109 3 (.register ⟨13, 2, 13⟩ unit 0))]

private def parent : L2Staking.State :=
  L2Staking.runCalls adapters (L2Staking.State.empty config) registrations
private def started : L2Staking.Result :=
  { state := L2Staking.onBlockStart parent 10 L2Staking.systemCaller 0 0 true }

private def stakingRules : Rules := ⟨fun _ ↦ true, fun _ ↦ 7⟩
private def stakingOrigin : GenerationOrigin := ⟨0, 0, 0, 7, ⟨60, 1152⟩⟩
private def anchor : Anchor := ⟨unit, 7⟩
private def candidateSet : List Member :=
  [⟨compressedKey 2 11, 2⟩, ⟨compressedKey 3 12, 3⟩, ⟨compressedKey 2 13, 1⟩]
private def inputAt (height : Nat) : Option DecisionInput :=
  if height = 10 then
    some ⟨L2StakingProtocol.snapshotWords started.state.snapshot, anchor, [compressedKey 2 5]⟩
  else none

-- The deployment bound holds at EW = 2 and fails at EW = 3.
example : config.valid 3 2 = true ∧ config.valid 3 3 = false := by decide +kernel
example : L2Staking.blockStartTransition parent 10 L2Staking.systemCaller 0 0 true =
    some started := by decide +kernel
example : usableCandidate stakingRules 10 anchor.minTotalStake
    (L2StakingProtocol.snapshotWords started.state.snapshot) = some candidateSet := by
  decide +kernel

private theorem canonical : CanonicalRegistration adapters address := by
  intro caller key pop accepted
  simpa [adapters] using accepted

private theorem paysOut : PaysOut adapters := fun _ _ ↦ rfl

/-- The member with key prefix 2 and x 11 exits at 10. -/
private def exitCalls : List (Nat × L2Staking.Call) := [(10, .transaction 110 1 (.requestExit 0))]
private def exited : L2Staking.State := L2Staking.runCalls adapters started.state exitCalls
private def report (height : Nat) : L2Staking.Context := ⟨height, 100 + height, 5, false⟩
private def voteAt (round : Nat) (hash : Hash) : L2Staking.Vote :=
  ⟨2, 12, round, ⟨some hash, 1, some 900⟩, 0, 0, 0⟩
private def slash (round : Nat) : L2Staking.Action :=
  .slashDoubleSign 0 (voteAt 0 741) (voteAt round 742) 11 11

-- Theorem 3's premises hold together, and at report height 16 its window applies to the
-- exited member: the bond is still registered and unwithdrawn.
example : ∃ held, L2Staking.bondAt exited 0 = some held ∧ held.withdrawn = false := by
  obtain ⟨-, -, signers⟩ := candidate_double_sign_slashable (origin := stakingOrigin)
    (originKeys := [compressedKey 2 5]) (inputAt := inputAt) (unsettled := 3)
    (evidenceWindow := 2) (parent := parent) (started := started) (decided := 10)
    (generation := 0) (missBitmap := 0) (anchor := anchor)
    (fallbackKeys := [compressedKey 2 5]) (members := candidateSet) (rules := stakingRules)
    canonical paysOut ⟨config, registrations, rfl⟩ (by decide +kernel) (by decide +kernel)
    (by decide) rfl (by decide) (by decide +kernel)
  obtain ⟨-, id, -, -, registered, -, -, -, run⟩ := signers _ List.mem_cons_self
  have first : L2Staking.bondForKey started.state (address (compressedKey 2 11)) = some 0 := by
    decide +kernel
  rw [first] at registered
  cases registered
  obtain ⟨held, heldAt, unwithdrawn, -, -⟩ :=
    run exitCalls (report 16) (by decide) (by decide) rfl
  exact ⟨held, heldAt, unwithdrawn⟩

-- At 16, the last admissible height, the report takes all principal: the bounty and the rest
-- to the sink. The owner's withdrawal at 16 is still rejected.
example : (L2Staking.bondAt exited 0).map L2Staking.Bond.exitHeight = some 10 := by
  decide +kernel
example : (L2Staking.execute exited adapters (report 16) (slash 0)).map (fun result ↦
      ((L2Staking.bondAt result.state 0).map L2Staking.Bond.effStake,
        L2Staking.paidOut result.transfers, result.transfers)) =
    some (some 0, 2 * unit, [.pay 5 173472347, .pay 99 1561251129]) := by decide +kernel
example : L2Staking.execute exited adapters ⟨16, 116, 1, false⟩ (.withdraw 0 1) = none := by
  decide +kernel

-- One block too late: at 17 the owner withdraws first and the report is rejected.
private def withdrawnAt17 : L2Staking.State :=
  L2Staking.runCalls adapters exited [(17, .transaction 117 1 (.withdraw 0 1))]
example : (L2Staking.bondAt withdrawnAt17 0).map L2Staking.Bond.withdrawn = some true ∧
    L2Staking.execute withdrawnAt17 adapters (report 17) (slash 0) = none := by decide +kernel

-- Cross-round evidence, rounds 0 and 1, is rejected.
example : L2Staking.execute exited adapters (report 16) (slash 1) = none := by decide +kernel

/-- Guest votes reported field for field, with the vote key's address as the signature. -/
private def encode : Option BlockId → L2Staking.VoteBlockId
  | none => ⟨none, 0, none⟩
  | some id => ⟨some id.hash, id.partSetTotal, some id.partSetHash⟩

private def reportOf (vote : Vote) : Report :=
  ⟨⟨vote.voteType, vote.height, vote.round, encode vote.blockId, 0, 0, 0⟩, address vote.key⟩

private theorem encode_injective : ∀ {x y : Option BlockId}, encode x = encode y → x = y
  | none, none, _ => rfl
  | none, some _, same => by simp [encode] at same
  | some _, none, same => by simp [encode] at same
  | some ⟨_, _, _⟩, some ⟨_, _, _⟩, same => by
    simp only [encode, L2Staking.VoteBlockId.mk.injEq, Option.some.injEq] at same
    obtain ⟨rfl, rfl, rfl⟩ := same
    rfl

private theorem reports : ReportsVotes verify chainId 0 address adapters.recoverVote reportOf :=
  ⟨fun _ _ ↦ ⟨rfl, rfl, rfl, rfl, rfl⟩, fun _ _ _ _ same ↦ encode_injective same⟩

-- The evidence link's premises hold together: the guest pair of `compressedKey 2 11` at 12,
-- reported, passes `doubleSign` against bond 0.
private def guestVote (hash : Hash) : Vote :=
  ⟨compressedKey 2 11, 2, 12, 0, some ⟨hash, 1, 900⟩, 92, [38]⟩
example : L2Staking.doubleSign exited adapters 0 (reportOf (guestVote 741)).vote
    (reportOf (guestVote 742)).vote (reportOf (guestVote 741)).signature
    (reportOf (guestVote 742)).signature = true :=
  double_sign_reported reports
    ⟨rfl, rfl, Or.inr rfl, rfl, rfl, rfl, by decide, rfl, rfl⟩ (by decide)
    (by decide +kernel) (by decide +kernel)

end Etna.AccountabilityRegression
