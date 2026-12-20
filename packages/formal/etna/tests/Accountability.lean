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
private def origin : GenerationOrigin := ⟨40, 100, 200, 10, ⟨1152⟩⟩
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

/-! Three bonds register at 127. A full store records them at 128, then bond 0 exits.
The decision at 255 still selects it for 257, exactly 129 blocks after exit. With U = 3 and
an evidence window of 2, withdrawal first succeeds at 128 + 129 + 3 + 2 = 262. -/

private def address (key : Hash) : Nat := key % 2^160

private def adapters : L2Staking.Adapters :=
  { registerOK := fun _ key _ ↦ decide (key.ckPrefix < 2^8 ∧
      key.ckAddr = address (compressedKey key.ckPrefix key.ckX))
    recoverVote := fun _ _ signature ↦ some signature
    transfersOK := fun _ ↦ true }

private def unit : Nat := 867361738
private def config : L2Staking.Config := ⟨3, unit, unit, 1, 1, 10000, 134, 1000, 99, 9, 2500, 0⟩

private def history : List (Nat × L2Staking.Call) :=
  [(127, .transaction 227 1 (.register ⟨11, 2, 11⟩ (2 * unit) 0)),
   (127, .transaction 227 2 (.register ⟨12, 3, 12⟩ (3 * unit) 0)),
   (127, .transaction 227 3 (.register ⟨13, 2, 13⟩ unit 0)),
   (128, .blockStart 0 0 true), (128, .transaction 228 1 (.requestExit 0)),
   (129, .blockStart 0 0 true)]

private def parent : L2Staking.State :=
  L2Staking.runCalls adapters (L2Staking.State.empty config) history
private def started : L2Staking.Result :=
  { state := L2Staking.onBlockStart parent 255 L2Staking.systemCaller 0 0 true }

private def stakingRules : Rules := ⟨fun _ ↦ true, fun _ ↦ 7⟩
private def stakingOrigin : GenerationOrigin := ⟨0, 0, 0, 7, ⟨1152⟩⟩
private def anchor : Anchor := ⟨unit, 7⟩
private def candidateSet : List Member :=
  [⟨compressedKey 2 11, 2⟩, ⟨compressedKey 3 12, 3⟩, ⟨compressedKey 2 13, 1⟩]
private def inputAt (height : Nat) : Option DecisionInput :=
  if height = 255 then
    some ⟨L2StakingProtocol.snapshotWords started.state.snapshot, anchor, [compressedKey 2 5]⟩
  else none

-- The deployment bound holds at EW = 2 and fails at EW = 3.
example : config.valid 3 2 = true ∧ config.valid 3 3 = false := by decide +kernel
example : L2Staking.blockStartTransition parent 255 L2Staking.systemCaller 0 0 true =
    some started := by decide +kernel
example : usableCandidate stakingRules 255 anchor.minTotalStake
    (L2StakingProtocol.snapshotWords started.state.snapshot) = some candidateSet := by
  decide +kernel

private theorem canonical : CanonicalRegistration adapters address := by
  intro caller key pop accepted
  simpa [adapters] using accepted

private theorem paysOut : PaysOut adapters := fun _ _ ↦ rfl

-- The exit already cleared the live seat. Only the next boundary removes its stored power.
example : (L2Staking.seatOfBond started.state 0, started.state.snapshot.lastFullStoreHeight,
    started.state.snapshot.height, started.state.snapshot.totalStake,
    (L2Staking.onBlockStart started.state 256 L2Staking.systemCaller 0 0 true).snapshot.totalStake)
    = (none, 128, 255, 6 * unit, 4 * unit) := by decide +kernel

-- At exit + 130, the decision at 256 has dropped the member that signed through 257.
example :
    let refreshed := L2Staking.onBlockStart started.state 256 L2Staking.systemCaller 0 0 true
    usableCandidate stakingRules 256 anchor.minTotalStake
      (L2StakingProtocol.snapshotWords refreshed.snapshot) = some candidateSet.tail :=
  by decide +kernel

private def report (height : Nat) : L2Staking.Context := ⟨height, 100 + height, 5, false⟩
private def voteAt (round : Nat) (hash : Hash) : L2Staking.Vote :=
  ⟨2, 257, round, ⟨some hash, 1, some 900⟩, 0, 0⟩
private def slash (round : Nat) : L2Staking.Action :=
  .slashDoubleSign 0 (voteAt 0 741) (voteAt round 742) 11 11

-- At the end of the window the exited member is still registered and unwithdrawn.
example : ∃ held, L2Staking.bondAt started.state 0 = some held ∧ held.withdrawn = false ∧
    257 ≤ held.exitHeight + 129 := by
  obtain ⟨-, -, _, _, -, -, -, -, signers⟩ := candidate_double_sign_slashable
    (origin := stakingOrigin) (originKeys := [compressedKey 2 5]) (inputAt := inputAt)
    (unsettled := 3) (evidenceWindow := 2) (parent := parent) (started := started)
    (decided := 255) (generation := 0) (missBitmap := 0) (anchor := anchor)
    (fallbackKeys := [compressedKey 2 5]) (members := candidateSet) (rules := stakingRules)
    canonical paysOut ⟨config, history, rfl, by decide +kernel, by decide +kernel⟩
    (by decide +kernel) (by decide +kernel) (by decide) rfl (by decide) (by decide +kernel)
  obtain ⟨-, id, -, -, registered, -, -, -, run⟩ := signers _ List.mem_cons_self
  have first : L2Staking.bondForKey started.state (address (compressedKey 2 11)) = some 0 := by
    decide +kernel
  rw [first] at registered
  cases registered
  obtain ⟨held, heldAt, unwithdrawn, last, -, -⟩ :=
    run [] (report 261) (by decide) (by decide) rfl
  exact ⟨held, heldAt, unwithdrawn, last⟩

-- At 261, the last guaranteed height, the report takes all principal: the bounty and the rest
-- to the sink. The owner's withdrawal at 261 is still rejected.
example : (L2Staking.bondAt started.state 0).map L2Staking.Bond.exitHeight = some 128 := by
  decide +kernel
example : (L2Staking.execute started.state adapters (report 261) (slash 0)).map (fun result ↦
      ((L2Staking.bondAt result.state 0).map L2Staking.Bond.effStake,
        L2Staking.paidOut result.transfers, result.transfers)) =
    some (some 0, 2 * unit, [.pay 5 173472347, .pay 99 1561251129]) := by decide +kernel
example : L2Staking.execute started.state adapters ⟨261, 361, 1, false⟩ (.withdraw 0 1) = none := by
  decide +kernel

-- One block too late: at 262 the owner withdraws first and the report is rejected.
private def withdrawnAt262 : L2Staking.State :=
  L2Staking.runCalls adapters started.state [(262, .transaction 362 1 (.withdraw 0 1))]
example : (L2Staking.bondAt withdrawnAt262 0).map L2Staking.Bond.withdrawn = some true ∧
    L2Staking.execute withdrawnAt262 adapters (report 262) (slash 0) = none := by decide +kernel

-- Cross-round evidence, rounds 0 and 1, is rejected.
example : L2Staking.execute started.state adapters (report 261) (slash 1) = none := by
  decide +kernel

/-- Guest votes reported field for field, with the vote key's address as the signature. -/
private def encode : Option BlockId → L2Staking.VoteBlockId
  | none => ⟨none, 0, none⟩
  | some id => ⟨some id.hash, id.partSetTotal, some id.partSetHash⟩

private def reportOf (vote : Vote) : Report :=
  ⟨⟨vote.voteType, vote.height, vote.round, encode vote.blockId, 0, 0⟩, address vote.key⟩

private theorem encode_injective : ∀ {x y : Option BlockId}, encode x = encode y → x = y
  | none, none, _ => rfl
  | none, some _, same => by simp [encode] at same
  | some _, none, same => by simp [encode] at same
  | some ⟨_, _, _⟩, some ⟨_, _, _⟩, same => by
    simp only [encode, L2Staking.VoteBlockId.mk.injEq, Option.some.injEq] at same
    obtain ⟨rfl, rfl, rfl⟩ := same
    rfl

private theorem reports : ReportsVotes verify chainId 0 address adapters.recoverVote reportOf :=
  ⟨fun _ _ ↦ ⟨rfl, rfl, rfl, rfl⟩, fun _ _ _ _ same ↦ encode_injective same⟩

-- The evidence link's premises hold together: the guest pair of `compressedKey 2 11` at 257,
-- reported, passes `doubleSign` against bond 0.
private def guestVote (hash : Hash) : Vote :=
  ⟨compressedKey 2 11, 2, 257, 0, some ⟨hash, 1, 900⟩, 92, [38]⟩
example : L2Staking.doubleSign started.state adapters 0 (reportOf (guestVote 741)).vote
    (reportOf (guestVote 742)).vote (reportOf (guestVote 741)).signature
    (reportOf (guestVote 742)).signature = some 0 :=
  double_sign_reported reports
    ⟨rfl, rfl, Or.inr rfl, rfl, rfl, rfl, by decide, rfl, rfl⟩ (by decide)
    (by decide +kernel) (by decide) (by decide +kernel)

-- The transaction follows the full store. The key still holds a third of the power for 130.
private def recorded : L2Staking.State :=
  let registrations := [11, 12, 13, 14, 15].map fun x ↦
    (127, L2Staking.Call.transaction 227 x
      (.register ⟨x, 2, x⟩ (if x = 11 then 2 * unit else unit) 0))
  L2Staking.runCalls adapters (L2Staking.State.empty { config with nMax := 5 })
    (registrations ++ [(128, .blockStart 0 0 true)])

private def slashEvidence := L2Staking.Action.slashDoubleSign 0
  { voteAt 0 741 with height := 127 } { voteAt 0 742 with height := 127 } 11 11

private def afterSlash : L2Staking.State :=
  L2Staking.runCalls adapters recorded [(128, .transaction 228 5 slashEvidence)]

private def remaining : List Member := [12, 13, 14, 15].map fun x ↦ ⟨compressedKey 2 x, 1⟩
private def beforeHalt : List Member := ⟨compressedKey 2 11, 2⟩ :: remaining
private def recovered (state : L2Staking.State) : L2Staking.State :=
  let checkpoint := L2Staking.onBlockStart state 129 L2Staking.systemCaller 0 0 true
  L2Staking.onBlockStart checkpoint 130 L2Staking.systemCaller 1 0 true

-- RECOV-8-21.p. The generation starts at 129 and no forfeiture is needed.
private def atRecovery := recovered afterSlash

example : decision stakingRules 128 (L2StakingProtocol.snapshotWords afterSlash.snapshot)
      anchor [a] = some beforeHalt ∧
    3 * votingPower remaining = 2 * votingPower beforeHalt ∧
    (L2Staking.bondAt atRecovery 0).map L2Staking.Bond.effStake = some 0 ∧
    L2Staking.execute atRecovery adapters ⟨130, 230, config.dao, false⟩
      (.forfeit 0 777 300) = none ∧
    usableCandidate stakingRules 130 unit (L2StakingProtocol.snapshotWords atRecovery.snapshot) =
      some remaining := by decide +kernel

-- RECOV-8-21.r. A 25% forfeiture at or below c leaves a positive balance,
-- but the lifetime flag rules out a second call even for a different incident.
private def forfeited := L2Staking.runCalls adapters recorded
  [(128, .transaction 228 config.dao (.forfeit 0 776 300))]

example : decision stakingRules 128 (L2StakingProtocol.snapshotWords forfeited.snapshot)
      anchor [a] = some beforeHalt ∧
    (L2Staking.bondAt (recovered forfeited) 0).map (fun b ↦ (b.effStake, b.forfeited, b.seat)) =
      some (3 * unit / 2, true, none) ∧
    L2Staking.execute (recovered forfeited) adapters ⟨130, 230, config.dao, false⟩
      (.forfeit 0 777 300) = none ∧
    usableCandidate stakingRules 130 unit
      (L2StakingProtocol.snapshotWords (recovered forfeited).snapshot) = some remaining := by
  decide +kernel

-- FORF-4.4-15. Slashing the remainder before c leaves the old snapshot unchanged.
example :
    let emptied := L2Staking.runCalls adapters forfeited [(128, .transaction 228 5 slashEvidence)]
    let restart := recovered emptied
    decision stakingRules 128 (L2StakingProtocol.snapshotWords emptied.snapshot)
      anchor [a] = some beforeHalt ∧
    (L2Staking.bondAt restart 0).map (fun b ↦ (b.effStake, b.forfeited)) = some (0, true) ∧
    L2Staking.execute restart adapters ⟨130, 230, config.dao, false⟩
      (.forfeit 0 777 300) = none := by decide +kernel

-- RECOV-8-59. Restarting from c discards a later slash but keeps an earlier forfeiture.
private def discardSlash (state : L2Staking.State) : Option (Nat × Nat × Bool) := do
  let checkpoint := L2Staking.onBlockStart state 129 L2Staking.systemCaller 0 0 true
  let suffix := L2Staking.runCalls adapters checkpoint
    [(130, .blockStart 0 0 true), (130, .transaction 230 5 slashEvidence)]
  let slashed ← L2Staking.bondAt suffix 0
  let restart := L2Staking.onBlockStart checkpoint 130 L2Staking.systemCaller 1 0 true
  let restored ← L2Staking.bondAt restart 0
  let result := L2Staking.execute restart adapters ⟨130, 230, config.dao, false⟩ (.forfeit 0 777 300)
  return (slashed.effStake, restored.effStake, result.isSome)

example : discardSlash forfeited = some (0, 3 * unit / 2, false) ∧
    discardSlash recorded = some (0, 2 * unit, true) := by decide +kernel

end Etna.AccountabilityRegression
