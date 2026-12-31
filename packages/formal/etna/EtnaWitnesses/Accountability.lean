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

/-- The sum of the keys' x coordinates. Like any hash of bounded length it gives some valid sets one
hash, but not two sets that the landings below read. -/
private def setHash (members : List Member) : Hash := (members.map (·.key % limit256)).sum
example : validMembers committeeRules [⟨a, 1⟩] = true ∧ validMembers committeeRules [⟨a, 2⟩] = true ∧
    setHash [⟨a, 1⟩] = setHash [⟨a, 2⟩] := by decide +kernel

private def chainId := "etna-generation-0"
private def verify : VerifyVote := fun domain vote ↦ domain == chainId && vote.signature == [38]

private def commitAt (key : Hash) (height round : Nat) (hash : Hash) : Commit :=
  ⟨height, round, ⟨hash, 1, 900⟩, [⟨key, 2, height, round, some ⟨hash, 1, 900⟩, 92, [38]⟩]⟩

private def header : CometHeader := ⟨41, none, setHash initial, setHash initial⟩
private def left : SegmentBlock := ⟨741, 641, header, fresh, some (commitAt a 41 0 741)⟩
private def right : SegmentBlock := ⟨742, 641, header, fresh, some (commitAt a 41 0 742)⟩
/-- The block at 42 above `below`. `a` signs it in round 0, and `b` signs 43. -/
private def above (below hash : Hash) : SegmentBlock :=
  ⟨hash, 642, ⟨42, some below, setHash initial, setHash candidate⟩,
    { fresh with snapshot := { fresh.snapshot with heightWord := 42 } },
    some (commitAt a 42 0 hash)⟩
/-- Two runs that fork at 41 and carry two commits each, at the fork and above it. The right run's
commit at 41 is in round 1. -/
private def longLeft : List SegmentBlock := [left, above 741 751]
private def longRight : List SegmentBlock :=
  [{ right with commit := some (commitAt a 41 1 742) }, above 742 752]

/-- Headers open at their hashes; the post-state opening returns each block's own input. -/
private def rules : BoundaryRules :=
  let blocks := longLeft ++ longRight
  ⟨committeeRules, fun hash ↦ (blocks.find? (·.cometHash == hash)).map (·.header),
    fun height hash ↦
      (blocks.find? fun blk ↦ blk.header.height == height && blk.elHash == hash).map (·.input),
    setHash⟩

/-- A landing gives no set to a height more than two past its last block. -/
private theorem segmentSet_bounded {rules : BoundaryRules} {origin : GenerationOrigin}
    {keys : List Hash} {seg : Segment} {height : Nat} {members : List Member}
    (signs : segmentSet rules origin keys seg height = some members) :
    height ≤ seg.checkpoint.height + seg.blocks.length + 2 := by
  obtain ⟨_, -, rest⟩ := Option.bind_eq_some_iff.mp signs
  split at rest
  · omega
  split at rest
  · omega
  split at rest
  · obtain ⟨_, found, -⟩ := Option.bind_eq_some_iff.mp rest
    have := (List.getElem?_eq_some_iff.mp found).1
    omega
  · contradiction

/-- `SetHashBinds` for landings whose sets all belong to a list that the hash separates. -/
private theorem binds_known {rules : BoundaryRules} {origin : GenerationOrigin} {keys : List Hash}
    {segments : List Segment} (known : List (List Member)) (bound : Nat)
    (short : ∀ seg ∈ segments, seg.checkpoint.height + seg.blocks.length + 2 < bound)
    (reads : ∀ seg ∈ segments, seg.openings.current ∈ known ∧ seg.openings.next ∈ known ∧
      ∀ height < bound, ∀ members ∈ segmentSet rules origin keys seg height, members ∈ known)
    (separates : ∀ members ∈ known, ∀ others ∈ known,
      (rules.hashValidatorSet members = rules.hashValidatorSet others ↔ members.Perm others)) :
    rules.SetHashBinds (setsRead rules origin keys segments) := by
  have isKnown : ∀ {members}, setsRead rules origin keys segments members → members ∈ known := by
    rintro members ⟨seg, listed, rfl | rfl | ⟨height, signs⟩⟩
    · exact (reads seg listed).1
    · exact (reads seg listed).2.1
    · exact (reads seg listed).2.2 height
        (Nat.lt_of_le_of_lt (segmentSet_bounded signs) (short seg listed)) members signs
  exact fun members others read otherRead _ _ ↦
    separates members (isKnown read) others (isKnown otherRead)

private def atOrigin (blocks : List SegmentBlock) : Segment := ⟨⟨40, 0, 0⟩, ⟨[], []⟩, blocks⟩

-- Each landing is accepted on its own.
example : ∀ run ∈ [[left], [right], longLeft, longRight],
    acceptSegment rules verify chainId origin [a] (atOrigin run) = true := by decide +kernel

private theorem opens : ∀ run ∈ [[left], [right], longLeft, longRight], ∀ seg ∈ [atOrigin run],
    ∀ last ∈ seg.blocks.getLast?,
      rules.openParentDecision last.header.height last.elHash = some last.input := by
  decide +kernel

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

private theorem setHash_binds {runs : List SegmentBlock × List SegmentBlock}
    (known : runs ∈ [([left], [right]), (longLeft, longRight)]) :
    rules.SetHashBinds (setsRead rules origin [a] [atOrigin runs.1, atOrigin runs.2]) := by
  have both : ∀ runs ∈ [([left], [right]), (longLeft, longRight)],
      ∀ seg ∈ [atOrigin runs.1, atOrigin runs.2],
        seg.checkpoint.height + seg.blocks.length + 2 < 45 ∧
        seg.openings.current ∈ [[], initial, candidate] ∧
        seg.openings.next ∈ [[], initial, candidate] ∧ ∀ height < 45,
          ∀ members ∈ segmentSet rules origin [a] seg height,
            members ∈ [[], initial, candidate] := by
    decide +kernel
  exact binds_known [[], initial, candidate] 45 (fun seg listed ↦ (both _ known seg listed).1)
    (fun seg listed ↦ (both _ known seg listed).2) (by decide +kernel)

-- Theorem 2's premises hold together: two accepted runs from the origin conflict at 41.
example := conflicting_landings_implicate_third (verify := verify) (chainId := chainId)
  (origin := origin) (originKeys := [a]) (firstRun := []) (secondRun := [])
  (setHash_binds (List.mem_cons_self : ([left], [right]) ∈ _)) (opens [left] (by decide))
  (opens [right] (by decide)) rfl rfl rfl rfl (by decide +kernel) (by decide +kernel) rfl rfl
  (⟨left, List.mem_singleton_self _, right, List.mem_singleton_self _, rfl, rfl, by decide⟩ :
    ConflictAt [left] [right] 41)

-- Theorem 2 holds for the commits that the caller names. The long runs cover the fork at 41 with
-- commits at 41 and 42. The pair at 41 spans rounds 0 and 1, so it shows only that `a` signed
-- both. The pair at 42 shares a round, so `a` double signed.
example : votingPower initial < 3 * votingPower (commonSigners verify chainId initial
      (commitAt a 41 0 741) (commitAt a 41 1 742)) ∧
    ∃ x ∈ (commitAt a 42 0 751).votes, ∃ y ∈ (commitAt a 42 0 752).votes,
      DoubleSign verify chainId a x y := by
  obtain ⟨fork, x, y, members, -, ⟨xIn, yIn, atX, atY, -, least⟩, signs, -, -, -, implicates⟩ :=
    conflicting_landings_implicate_third (verify := verify) (chainId := chainId)
      (origin := origin) (originKeys := [a]) (firstRun := []) (secondRun := [])
      (setHash_binds (List.mem_cons_of_mem _ List.mem_cons_self : (longLeft, longRight) ∈ _))
      (opens longLeft (by decide)) (opens longRight (by decide)) rfl rfl rfl rfl
      (by decide +kernel) (by decide +kernel) rfl rfl
      (⟨left, by decide, _, List.mem_cons_self, rfl, rfl, by decide⟩ :
        ConflictAt longLeft longRight 41)
  have heights : ∀ x ∈ longLeft, x.header.height = 41 ∨ 41 < x.header.height := by decide
  have lowest : ¬ 41 < fork := fun above ↦ least 41 above
    ⟨left, by decide, _, List.mem_cons_self, rfl, rfl, by decide⟩
  obtain rfl : fork = 41 := by have := heights x xIn; omega
  cases signs.symm.trans (show _ = some initial by decide +kernel)
  have onlyFork : ∀ x ∈ longLeft, x.header.height = 41 → x = left := by decide
  have onlyRight : ∀ y ∈ longRight, y.header.height = 41 → y = longRight.head (by decide) := by
    decide
  obtain rfl := onlyFork x xIn atX
  obtain rfl := onlyRight y yIn atY
  have atFork := implicates (commitAt a 41 0 741) (commitAt a 41 1 742)
    ⟨left, by decide, by decide, by decide +kernel, rfl, by decide +kernel, by decide +kernel⟩
    ⟨longRight.head (by decide), by decide, by decide, by decide +kernel, rfl, by decide +kernel,
      by decide +kernel⟩
  have aboveFork := implicates (commitAt a 42 0 751) (commitAt a 42 0 752)
    ⟨above 741 751, by decide, by decide, by decide +kernel, rfl, by decide +kernel,
      by decide +kernel⟩
    ⟨above 742 752, by decide, by decide, by decide +kernel, rfl, by decide +kernel,
      by decide +kernel⟩
  exact ⟨atFork.1, aboveFork.2 rfl rfl ⟨a, 1⟩ (by decide +kernel)⟩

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

/-- The owner of bond 0 sends `action` after the full store at 128. -/
private def historyWith (action : L2Staking.Action) : List (Nat × L2Staking.Call) :=
  [(127, .transaction 227 1 (.register ⟨11, 2, 11⟩ (2 * unit) 0)),
   (127, .transaction 227 2 (.register ⟨12, 3, 12⟩ (3 * unit) 0)),
   (127, .transaction 227 3 (.register ⟨13, 2, 13⟩ unit 0)),
   (128, .blockStart 0 0 true), (128, .transaction 228 1 action),
   (129, .blockStart 0 0 true)]
private def history := historyWith (.requestExit 0)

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

private theorem ledger : LedgerAt adapters 3 2 255 started.state :=
  ⟨config, history, parent, 0, 0, started, rfl, by decide +kernel, by decide +kernel,
    by decide +kernel, by decide +kernel, rfl⟩

-- At the end of the window the exited member is still registered and unwithdrawn.
example : ∃ held, L2Staking.bondAt started.state 0 = some held ∧ held.withdrawn = false ∧
    257 ≤ held.exitHeight + 129 := by
  obtain ⟨-, -, _, _, -, -, -, -, signers⟩ := candidate_double_sign_slashable
    (origin := stakingOrigin) (originKeys := [compressedKey 2 5]) (inputAt := inputAt)
    (anchor := anchor) (fallbackKeys := [compressedKey 2 5]) (members := candidateSet)
    (rules := stakingRules) canonical ledger (by decide) rfl (by decide) (by decide +kernel)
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

/-- A guest vote's block ID as the report holds it, field for field. -/
private def encode : Option BlockId → L2Staking.VoteBlockId
  | none => ⟨none, 0, none⟩
  | some id => ⟨some id.hash, id.partSetTotal, some id.partSetHash⟩

/-- The report of a guest vote, with the address of the vote's key as the signature. No premise
reads the timestamp, so it is zero. -/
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
    ⟨rfl, rfl, Or.inr rfl, rfl, rfl, rfl, by decide, by decide, by decide, by decide, rfl, rfl⟩
    (by decide) (by decide +kernel) (by decide) (by decide +kernel)

/-! From the landings to the stake. A generation starts at 254. The ledger above decides the set for
257 at 255, and that set signs two blocks at 257 in round 0. Block starts at 256 and 257 fail, so
the fallback key signs 258. -/

private def forkOrigin : GenerationOrigin := ⟨254, 0, 0, 7, ⟨1152⟩⟩
private def fallbackSet : List Member := [⟨compressedKey 2 5, 1⟩]
private def signedBy (members : List Member) (height : Nat) (hash : Hash) : Commit :=
  ⟨height, 0, ⟨hash, 1, 900⟩, members.map fun member ↦
    ⟨member.key, 2, height, 0, some ⟨hash, 1, 900⟩, 92, [38]⟩⟩
private def decidedInput : DecisionInput :=
  ⟨L2StakingProtocol.snapshotWords started.state.snapshot, anchor, [compressedKey 2 5]⟩
private def shared : List SegmentBlock :=
  [⟨755, 655, ⟨255, none, setHash fallbackSet, setHash fallbackSet⟩, decidedInput, none⟩,
    ⟨756, 656, ⟨256, some 755, setHash fallbackSet, setHash candidateSet⟩, decidedInput,
      some (signedBy fallbackSet 256 756)⟩]
private def forked (hash : Hash) : SegmentBlock :=
  ⟨hash, 657, ⟨257, some 756, setHash candidateSet, setHash fallbackSet⟩, decidedInput,
    some (signedBy candidateSet 257 hash)⟩
private def forkRules : BoundaryRules :=
  let blocks := shared ++ [forked 741, forked 742]
  ⟨stakingRules, fun hash ↦ (blocks.find? (·.cometHash == hash)).map (·.header),
    fun height hash ↦ (blocks.find? fun blk ↦ blk.header.height == height && blk.elHash == hash).map
      (·.input), setHash⟩
private def forkRun (hash : Hash) : Segment := ⟨⟨254, 0, 0⟩, ⟨[], []⟩, shared ++ [forked hash]⟩

private theorem forkOpens : ∀ hash ∈ [741, 742], ∀ seg ∈ [forkRun hash],
    ∀ last ∈ seg.blocks.getLast?,
      forkRules.openParentDecision last.header.height last.elHash = some last.input := by
  decide +kernel

/-- The composed theorem applies to the evidence that the caller names and to every ledger that left
the landed snapshot words: member 11's two votes at the fork take all the principal its bond holds
there. -/
private theorem fork_slashes {staking : L2Staking.State} (ledger : LedgerAt adapters 3 2 255 staking)
    (words : decidedInput.snapshot = L2StakingProtocol.snapshotWords staking.snapshot) :
    TakesPrincipal adapters staking (report 261) 0 11 (reportOf (guestVote 741))
      (reportOf (guestVote 742)) := by
  obtain ⟨fork, x, y, members, -, ⟨xIn, yIn, atX, atY, differ, -⟩, signs, -, -, covers⟩ :=
    conflicting_landings_slashable (rules := forkRules) (verify := verify) (chainId := chainId)
      (origin := forkOrigin) (originKeys := [compressedKey 2 5]) (firstStart := forkRun 741)
      (secondStart := forkRun 742) (firstRun := []) (secondRun := []) (report := reportOf)
      (generation := 0) (unsettled := 3) (evidenceWindow := 2) (height := 257)
      (binds_known [[], fallbackSet, candidateSet] 260 (by decide) (by decide +kernel)
        (by decide +kernel))
      (forkOpens 741 (by decide)) (forkOpens 742 (by decide)) rfl rfl rfl rfl (by decide +kernel)
      (by decide +kernel) rfl rfl canonical reports (by decide)
      ⟨forked 741, by decide +kernel, forked 742, by decide +kernel, rfl, rfl, by decide⟩
  have atFork : ∀ x ∈ shared ++ [forked 741], ∀ y ∈ shared ++ [forked 742],
      x.header.height = y.header.height → x.cometHash ≠ y.cometHash →
        x = forked 741 ∧ y = forked 742 := by decide +kernel
  obtain ⟨rfl, rfl⟩ := atFork x xIn y yIn (atX.trans atY.symm) differ
  subst atX
  cases signs.symm.trans (show _ = some candidateSet by decide +kernel)
  obtain ⟨-, slashes⟩ := covers (signedBy candidateSet 257 741) (signedBy candidateSet 257 742)
    ⟨_, xIn, Nat.le_refl _, by decide +kernel, rfl, by decide +kernel, by decide +kernel⟩
    ⟨_, yIn, Nat.le_refl _, by decide +kernel, rfl, by decide +kernel, by decide +kernel⟩
  exact (slashes 255 decidedInput rfl (by decide) (by decide +kernel) (by decide +kernel) rfl rfl
    staking ledger words ⟨compressedKey 2 11, 2⟩ (by decide +kernel) (by decide)).2
    (guestVote 741) (guestVote 742)
    ⟨rfl, rfl, Or.inr rfl, rfl, rfl, rfl, by decide, by decide, by decide, by decide, rfl, rfl⟩
    [] (report 261) (by decide) (by decide) rfl (Nat.zero_le _)

-- The two ledgers left the same words and hold 2 and 3 units for member 11.
private def raised : L2Staking.State := L2Staking.onBlockStart (L2Staking.runCalls adapters
  (L2Staking.State.empty config) (historyWith (.topUp 0 unit))) 255 L2Staking.systemCaller 0 0 true
private theorem raisedLedger : LedgerAt adapters 3 2 255 raised :=
  ⟨config, historyWith (.topUp 0 unit), _, 0, 0, { state := raised }, rfl, by decide +kernel,
    by decide +kernel, by decide +kernel, by decide +kernel, rfl⟩
example := fork_slashes ledger rfl
example := fork_slashes raisedLedger (by decide +kernel)
example : [started.state, raised].map
      (fun staking ↦ (L2Staking.bondAt staking 0).map L2Staking.Bond.effStake) =
    [some (2 * unit), some (3 * unit)] := by decide +kernel

-- The fork's set is the decided candidate.
example : signingSet stakingRules forkOrigin [compressedKey 2 5]
      (landedInput (shared ++ [forked 741])) 257 = some candidateSet ∧
    commonSigners verify chainId candidateSet (signedBy candidateSet 257 741)
      (signedBy candidateSet 257 742) = candidateSet := by decide +kernel

/-! A governance recovery ends the history that `LedgerAt` follows (RECOV-8-59). With U = 140 and an
evidence window of 2, c = 129 is the checkpoint both recoveries restart from. -/

private def slowConfig : L2Staking.Config := { config with withdrawalDelay := 271 }
example : slowConfig.valid 140 2 = true ∧ slowConfig.valid 140 3 = false := by decide +kernel

private def starts (generation first last : Nat) : List (Nat × L2Staking.Call) :=
  (List.range' first (last + 1 - first)).map (·, .blockStart generation 0 true)
private def joins (height x : Nat) : Nat × L2Staking.Call :=
  (height, .transaction (100 + height) x (.register ⟨x, 2, x⟩ unit 0))
private def atCheckpoint : L2Staking.State :=
  L2Staking.runCalls adapters (L2Staking.State.empty slowConfig) (joins 127 11 :: starts 0 128 129)
private def pair (signer height : Nat) : L2Staking.Action :=
  .slashDoubleSign 0 { voteAt 0 741 with height } { voteAt 0 742 with height } signer signer

-- Key 12 registers at 130, above c, and signs 258. Its report pays on the old chain. The recovery
-- voids the registration, so the same report reverts on the new one until the window ends at 400.
example :
    let old := L2Staking.runCalls adapters atCheckpoint
      (starts 0 130 130 ++ joins 130 12 :: starts 0 131 256)
    let new := L2Staking.runCalls adapters atCheckpoint (starts 1 130 399)
    (usableCandidate stakingRules 256 unit (L2StakingProtocol.snapshotWords old.snapshot)).map
        (·.map Member.key) = some [compressedKey 2 11, compressedKey 2 12] ∧
      (L2Staking.execute old adapters (report 258) (pair 12 258)).isSome = true ∧
      L2Staking.execute new adapters (report 399) (pair 12 258) = none := by decide +kernel

-- Key 11 keeps its bond at c and signs 264 on the old chain. On the new one it exits at 130 and
-- withdraws at 401, before its window ends at 264 + 140 + 2 = 406.
example :
    let old := L2Staking.runCalls adapters atCheckpoint (starts 0 130 262)
    let new := L2Staking.runCalls adapters atCheckpoint (starts 1 130 130 ++
      (130, .transaction 230 11 (.requestExit 0)) :: starts 1 131 401 ++
      [(401, .transaction 501 11 (.withdraw 0 11))])
    (usableCandidate stakingRules 262 unit (L2StakingProtocol.snapshotWords old.snapshot)).map
        (·.map Member.key) = some [compressedKey 2 11] ∧
      (L2Staking.bondAt new 0).map L2Staking.Bond.withdrawn = some true ∧
      L2Staking.execute new adapters (report 401) (pair 11 264) = none := by decide +kernel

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

-- STAKE-4.1-13a.h, RECOV-8-34.c. A seat is free, and the registration above c gets id 5. A recovery
-- discards it, and the next bond on the new chain gets the same id. A forfeiture authorized for the
-- discarded bond then takes stake of the new one unless its `validUntil` has passed.
example :
    let checkpoint := L2Staking.runCalls adapters recorded
      [(128, .transaction 228 11 (.requestExit 0)), (129, .blockStart 0 0 true)]
    let registers := fun generation x ↦ L2Staking.runCalls adapters checkpoint
      [(130, .blockStart generation 0 true), (130, .transaction 230 x (.register ⟨x, 2, x⟩ unit 0))]
    let forfeit := fun validUntil ↦ L2Staking.execute (registers 1 17) adapters
      ⟨130, 230, config.dao, false⟩ (.forfeit 5 777 validUntil)
    (L2Staking.bondAt checkpoint 5).isNone ∧
    [registers 0 16, registers 1 17].map (fun s ↦ (L2Staking.bondAt s 5).map (·.key.ckAddr)) =
      [some 16, some 17] ∧
    (forfeit 230).bind (fun r ↦ (L2Staking.bondAt r.state 5).map (·.effStake)) =
      some (unit - L2Staking.roundedPenalty unit config.forfeitBps) ∧
    (forfeit 229).isNone := by decide +kernel

end Etna.AccountabilityRegression
