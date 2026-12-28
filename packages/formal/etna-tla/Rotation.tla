---------------------------- MODULE Rotation ----------------------------
EXTENDS HandoverKeys, FiniteSets, TLC

Difference(old, new) ==
    LET a == Roster(old)
        b == Roster(new)
    IN Cardinality({k \in Keys(a) \cup Keys(b) : Weight(a,k) # Weight(b,k)})
\* The roster pairs are constant. Compute their differences once so
\* ENABLED does not rebuild a block's post-state for each weight lookup.
UpdateCounts == TLCEval([a \in RosterTags |-> [b \in RosterTags |-> Difference(a,b)]])
Changes(old, new) == UpdateCounts[old][new]
FirstMajority(tag) ==
    CHOOSE i \in DOMAIN Roster(tag) : Enough(tag,i) /\ ~Enough(tag,i-1)

\* COMM-4.3-13,16. Zero denotes an unusable snapshot. A candidate can
\* have exactly the fallback members and powers (mode 4).
SnapshotAt(post,h) ==
    IF Boundary THEN BoundaryCandidate(post,Absolute(h))
    ELSE CASE h = 44 -> 3
      [] cfg.rotation = 2 /\ h >= 47 -> 2
      [] cfg.rotation = 3 /\ h >= 46 -> 4
      [] cfg.rotation = 4 /\ h >= 46 -> 1
      [] OTHER -> 0
Rotate(old,h,post,snapshot,source,count) ==
    LET new == IF source = "candidate" THEN snapshot ELSE IF SixNodes THEN 6 ELSE 1
        delta == Changes(old.queued,new)
    IN [last |-> old.active, active |-> old.queued, queued |-> new,
        source |-> IF source = "candidate" THEN 2 ELSE 1, updates |-> delta,
        changed |-> IF delta > 0 THEN h + 2 ELSE old.changed,
        post |-> post,
        votes |-> 0, quorum |-> PrefixPower(old.active,count),
        cut |-> old.cut, response |-> 0]
AdvanceWithVote(h,late) ==
    IF ~Rotating THEN f.seats ELSE
    LET old == f.seats
        post == IF Boundary THEN PostState(Absolute(h),late) ELSE 0
        snapshot == SnapshotAt(post,h)
        source == IF h = 45 THEN f.keys45 ELSE ChooseSet(snapshot # 0, ListHeld)
        count == IF h <= 45 THEN FirstMajority(old.active) ELSE old.votes
    IN Rotate(old,h,post,snapshot,source,count)
AdvanceSeats(h) == AdvanceWithVote(h,FALSE)

StableSeats(post,first) ==
    [last |-> first, active |-> first, queued |-> first,
     source |-> IF first = 6 THEN 1 ELSE 2, updates |-> 0,
     changed |-> IF StakeSwitch THEN 1 ELSE 0, votes |-> 0,
     quorum |-> PrefixPower(first,FirstMajority(first)),
     cut |-> "none", response |-> 0, post |-> post]

\* Build the committed prefix from 116 or 224 with the same block-start,
\* threshold and H+2 rules. No checkpoint scheduling in this prefix.
\* Split the interval to bound the evaluator's recursion depth.
RECURSIVE MissHistory(_,_,_)
MissHistory(old,first,last) ==
    IF first = last THEN
        LET post == MissPost(old.post,first,old.last,FALSE)
            snapshot == CandidateAt(post,first,7000)
        IN <<Rotate(old,first,post,snapshot,ChooseSet(snapshot # 0,TRUE),FirstMajority(old.active))>>
    ELSE LET mid == (first+last) \div 2
             left == MissHistory(old,first,mid)
         IN left \o MissHistory(left[Len(left)],mid+1,last)
MissPrefix ==
    LET first == IF MissEligibility THEN 6 ELSE 2000
    IN MissHistory(StableSeats(BeforeMiss,first),BeforeMiss.height+1,Absolute(44))

\* Enter at the committed app prefix through 43, or 44 for the six nodes.
\* Source belongs to the furthest set. Reset only the window-local clock.
InitialSeats ==
    IF MissWindow THEN
        LET prefix == MissPrefix IN [prefix[Len(prefix)] EXCEPT !.changed = 0]
    ELSE IF SixNodes THEN
       LET post == InitialPost
           first == IF post.seats.stake < InitialMinimum THEN 6 ELSE post.seats.members
       IN StableSeats(post,first)
    ELSE IF Rotating THEN [last |-> 0, active |-> 2, queued |-> 2, source |-> 2,
                      updates |-> 0, changed |-> 44, votes |-> 0, quorum |-> 0,
                      cut |-> "none", response |-> 0, post |-> InitialPost]
    ELSE 0

\* The block and response are saved at either cut. Reopen and a successful
\* trust check are one step. Info distinguishes the two handshake paths.
\* Comet still has the previous sets until it saves the replayed state.
RotationTip == IF Boundary THEN BoundaryTip ELSE 49
InterruptHeight == IF cfg.rotation \in 19..26 THEN 54 ELSE 45
BeforeCommit == cfg.rotation = 5 \/ cfg.rotation \in 11..14 \/ cfg.rotation \in 19..22
AfterCommit == cfg.rotation = 6 \/ cfg.rotation \in 15..18 \/ cfg.rotation \in 23..26
RotationCrash == BeforeCommit \/ AfterCommit
RotationOpen == RotationCrash /\ f.seats.cut = "open"
CommitteeHeight == IF RotationOpen THEN InterruptHeight - 1 ELSE Applied
InterruptRotation ==
    /\ f.finalized45 /\ Applied + 1 = InterruptHeight /\ Decided = InterruptHeight
    /\ f.seats.cut = "none"
    /\ f' = [f EXCEPT !.seats.cut = "open", !.seats.response = AdvanceSeats(Decided),
                       !.blocks = IF AfterCommit THEN Append(@, chain[Decided-41]) ELSE @]
RecoverRotation ==
    /\ RotationOpen /\ Decided = InterruptHeight /\ Trusted
    /\ IF Applied < Decided
       THEN LET cut == c.cuts[Decided-41] IN Ancestor(cut, f.blocks) /\ Within(Decided,cut) /\ f.ready
       ELSE Applied = Decided
    \* A live replay computes the effect again. In the saved-response
    \* branch Comet installs the original effect without running the app.
    /\ f' = [f EXCEPT !.seats = IF Applied < Decided
                                  THEN [AdvanceSeats(Decided) EXCEPT !.cut = "live"]
                                  ELSE [f.seats.response EXCEPT !.cut = "saved"],
                       !.blocks = IF Applied < Decided THEN Append(@, chain[Decided-41]) ELSE @]
    /\ UNCHANGED chain

\* Handover supplies the decision at 45. From 46 on, collect valid
\* same-block precommits up to the first strict quorum. Later matching
\* votes stutter. Only the selected interruption splits a later Commit.
CollectVotes ==
    /\ Rotating /\ ~RotationOpen /\ Applied >= 45 /\ Applied < RotationTip
    /\ s.phase = "live"
    \* A pending trust read for 126 gates new votes, not application of
    \* the already decided 137 whose anchor still proves 125.
    /\ Trusted \/ (PendingStakeSwitch /\ ~c.revoked)
    /\ Within(Applied+1,c.candidate)
    /\ IF Decided = Applied
       THEN IF Enough(f.seats.active,f.seats.votes)
            THEN chain' = Append(chain,Decided+1) /\ UNCHANGED f
            ELSE /\ f.seats.votes < Len(Roster(f.seats.active))
                 /\ f' = [f EXCEPT !.seats.votes = @ + 1] /\ UNCHANGED chain
       ELSE /\ Ancestor(c.cuts[Decided-41], f.blocks)
            /\ IF RotationCrash /\ Decided = InterruptHeight
               THEN InterruptRotation
               ELSE \E late \in (IF ReturnVote(Absolute(Decided)-1) THEN BOOLEAN ELSE {FALSE}) :
                      f' = [f EXCEPT !.blocks = Append(@, chain[Decided-41]),
                                     !.seats = AdvanceWithVote(Decided,late)]
            /\ UNCHANGED chain
RotationWork == RecoverRotation \/ CollectVotes

\* Absolute signing heights and independently counted differences.
MissSet(h) ==
    IF MissEligibility THEN IF h < 130 THEN 6 ELSE IF cfg.rotation = 39 THEN SharedReduced ELSE 2000
    ELSE IF MissRetry /\ h >= 258 THEN IF RetryWithVote /\ h >= RetryStore+2 THEN 1620 ELSE 6
    ELSE CASE h < 258 -> 2000 [] h >= 386 -> 1500
           [] OTHER -> IF StopAt = 225 THEN 6 ELSE 1620
MissChanges(h) ==
    IF MissEligibility THEN IF h = 128 THEN 6 ELSE 0
    ELSE IF MissRetry THEN IF h = 256 \/ (RetryWithVote /\ h = RetryStore) THEN 6 ELSE 0
    ELSE IF h \in {256,384} THEN (IF StopAt = 225 THEN 6 ELSE 1) ELSE 0
MissQuorum(r,h) ==
    LET members == Roster(r.last)
    IN /\ 3 * Weight(members,MissKey) < TotalPower(r.last)
       /\ 3 * r.quorum > 2 * TotalPower(r.last)
       /\ Offline(h) \/ ReturnVote(h) =>
            \A i \in 1..FirstMajority(r.last) : members[i][1] # MissKey
ExpectedSet(h) ==
    IF MissWindow THEN MissSet(Absolute(h))
    ELSE IF SeatWindow THEN
        CASE Absolute(h) < 258 -> 7
          [] Absolute(h) >= 386 -> 8
          [] OTHER -> CASE ExitAt = 253 -> 8 [] ExitAt = 254 -> 6 [] ExitAt = 256 -> 7
    ELSE IF StakeSwitch THEN
        CASE h < 47 -> 6
          [] h \in 47..55 -> 7
          [] h = 56 -> IF cfg.rotation = 27 THEN 6 ELSE 7
          [] OTHER -> IF cfg.rotation = 27 THEN 7 ELSE 6
    ELSE IF Boundary THEN
        CASE h <= 46 -> 2
          [] SnapshotMode = 8 /\ h >= 48 -> 3
          [] SnapshotMode = 9 /\ h >= 49 -> 3
          [] SnapshotMode = 10 /\ (h = 48 \/ h >= 50) -> 3
          [] OTHER -> 1
    ELSE CASE h <= 45 -> 2 [] h = 46 -> 3
      [] cfg.rotation = 2 /\ h >= 49 -> 2
      [] cfg.rotation = 3 /\ h >= 48 -> 4
      [] OTHER -> 1
ExpectedChanges(h) ==
    IF MissWindow THEN MissChanges(Absolute(h))
    ELSE IF SeatWindow THEN
        CASE Absolute(h) = 256 -> (CASE ExitAt = 253 -> 2 [] ExitAt = 254 -> 6 [] ExitAt = 256 -> 0)
          [] Absolute(h) = 384 -> (CASE ExitAt = 253 -> 0 [] ExitAt = 254 -> 5 [] ExitAt = 256 -> 2)
          [] OTHER -> 0
    ELSE IF StakeSwitch THEN
        IF h \in {45,55} \/ (h = 54 /\ cfg.rotation = 27) THEN 6 ELSE 0
    ELSE IF Boundary THEN
        IF h = 45 THEN 5 ELSE IF ExpectedSet(h+1) # ExpectedSet(h+2) THEN 6 ELSE 0
    ELSE CASE h = 44 -> 5 [] h = 45 -> 6
           [] h = 46 /\ cfg.rotation = 3 -> 3
           [] h = 47 /\ cfg.rotation = 2 -> 5 [] OTHER -> 0
ChangeHeight(h) ==
    \* Zero denotes no change since the start of this window.
    IF MissEligibility THEN IF h >= 45 THEN 47 ELSE 0
    ELSE IF RetryWithVote /\ Absolute(h) >= RetryStore THEN RetryStore - 199 + 2
    ELSE IF MissWindow THEN IF h >= 57 THEN 59 ELSE 0
    ELSE IF SeatWindow THEN IF h >= 57 /\ cfg.rotation \in {29,30,33,34} THEN 59 ELSE 0
    ELSE IF StakeSwitch THEN
        CASE h = 44 -> 1
          [] h \in 45..53 -> 47
          [] h = 54 -> IF cfg.rotation = 27 THEN 56 ELSE 47
          [] OTHER -> 57
    ELSE IF Boundary THEN
        CASE h = 44 -> 44
          [] SnapshotMode = 8 /\ h >= 46 -> 48
          [] SnapshotMode = 9 /\ h >= 47 -> 49
          [] SnapshotMode = 10 /\ h >= 46 -> IF h >= 48 THEN 50 ELSE h+2
          [] OTHER -> 47
    ELSE CASE h = 44 -> 46 [] h >= 47 /\ cfg.rotation = 2 -> 49
           [] h >= 46 /\ cfg.rotation = 3 -> 48 [] OTHER -> 47
RotationSafety ==
    Rotating /\ Applied >= 44 =>
        LET r == f.seats
            h == CommitteeHeight
        IN /\ SnapshotSafety(h)
           /\ r.last = ExpectedSet(h) /\ r.active = ExpectedSet(h+1) /\ r.queued = ExpectedSet(h+2)
           /\ r.source = IF ExpectedSet(h+2) \notin {1,6} \/ (cfg.rotation = 4 /\ h >= 46)
                         THEN 2 ELSE 1
           /\ r.updates = ExpectedChanges(h) /\ r.changed = ChangeHeight(h)
           /\ RotationOpen =>
                /\ f.finalized45 /\ Decided = InterruptHeight /\ Trusted
                /\ Applied = IF BeforeCommit THEN h ELSE h + 1
           /\ ~RotationOpen =>
                /\ r.response = 0
                /\ r.cut = IF h < InterruptHeight THEN "none"
                           ELSE CASE BeforeCommit -> "live" [] AfterCommit -> "saved" [] OTHER -> "none"
           /\ r.quorum = CASE r.last \in {1,6} -> 3 [] r.last = 2 -> 12 [] r.last \in {7,8} -> 6
                           [] r.last = 3 -> 14 [] r.last = 4 -> 11
                           [] r.last \in CandidatePowers \cup {SharedReduced} -> 6000
           /\ MissWindow => MissQuorum(r, Absolute(h))
           /\ r.votes \in 0..Len(Roster(r.active))
           /\ Decided > Applied /\ Applied >= 45 =>
                3 * PrefixPower(r.active,r.votes) > 2 * TotalPower(r.active)
RotationOrder ==
    Rotating =>
       /\ Decided' > Decided /\ Decided >= 45 =>
            /\ Applied = Decided /\ chain'[Decided'-41] = Decided'
            /\ UNCHANGED f
            /\ c'.cuts[Decided'-41] = IF Boundary /\ Decided' >= 54 THEN c.final ELSE c.cuts[3]
       /\ CommitteeHeight' > CommitteeHeight /\ CommitteeHeight >= 43 =>
            /\ f'.seats.last = f.seats.active /\ f'.seats.active = f.seats.queued
            /\ f'.seats.votes = 0
            /\ MissWindow =>
                 LET old == f.seats.post
                     post == f'.seats.post
                 IN /\ post.bit = (post.missed /\ old.bond.held)
                    /\ MissEligibility => EligibilityStep(old,post)
                    /\ post.missed => MissKey \in Keys(Roster(f.seats.last))
                    /\ PayoutFails(Absolute(CommitteeHeight')) =>
                         /\ post.bit /\ old.bond.count = 29
                         /\ post = [old EXCEPT !.bit = post.bit, !.missed = post.missed]
                    /\ post.seats # old.seats =>
                          CASE MissEligibility -> post.height = 128
                            [] MissRetry -> post.height = RetryStore
                            [] OTHER -> post.height \in {256,384}
                    /\ ~post.bond.held => post.bond.count = 0
            /\ SeatWindow =>
                 /\ f'.seats.post.seats = IF Absolute(CommitteeHeight') \in {256,384}
                                           THEN f.seats.post.live ELSE f.seats.post.seats
                 /\ f'.seats.post.live # f.seats.post.live =>
                      Absolute(CommitteeHeight') \in {ExitAt, ExitAt + 2}
            /\ RotationCrash /\ CommitteeHeight' = InterruptHeight => RotationOpen
       /\ RotationOpen' /\ ~RotationOpen =>
            /\ Applied + 1 = InterruptHeight /\ Decided = InterruptHeight /\ f.finalized45
            /\ UNCHANGED <<chain, c.cuts, CommitteeHeight>>
            /\ f'.seats = [f.seats EXCEPT !.cut = "open", !.response = AdvanceSeats(Decided)]
       /\ RotationOpen /\ ~RotationOpen' =>
            /\ CommitteeHeight' = Decided /\ Applied' = Decided
            /\ UNCHANGED <<chain, c.cuts>>
            /\ [f'.seats EXCEPT !.cut = "none"] = f.seats.response
       /\ CommitteeHeight' = CommitteeHeight /\ ~RotationOpen' =>
            /\ f'.seats = [f.seats EXCEPT !.votes = f'.seats.votes]
            /\ f'.seats.votes # f.seats.votes =>
                 Applied >= 45 /\ Decided = Applied /\ f'.seats.votes = f.seats.votes + 1
RotationProgress(last) ==
    \* Only internal work is fair. Neither an L1 landing nor a trust poll is promised.
    /\ (Rotating /\ Applied = 45) ~> (Applied = IF Boundary THEN 53 ELSE RotationTip)
    /\ \A h \in 53..last :
        (AtSnapshotLimit /\ Applied = h /\ c.matched.height = h + 1 - cfg.limit)
          ~> (CommitteeHeight = h+1)
    /\ RotationOpen ~> (CommitteeHeight = InterruptHeight)

NoQueuedFallback == ~(Rotating /\ Applied = 45 /\ f.seats.queued = 1 /\ f.seats.active = 3)
NoWeightedMajority == ~(Rotating /\ Applied = 45 /\ Decided = 46 /\ f.seats.votes = 2)
NoExactTwoThirds == ~(Rotating /\ Applied = 46 /\ f.seats.votes = 2 /\ Decided = 46)
NoFallbackQuorum == ~(Rotating /\ Applied = 46 /\ f.seats.votes = 3 /\ Decided = 47)
NoFallbackRetained == ~(cfg.rotation = 1 /\ Applied = 49 /\ f.seats.source = 1)
NoReturnToCandidate == ~(cfg.rotation = 2 /\ Applied = 49 /\ f.seats.last = 2)
NoPartialRotation == ~(cfg.rotation = 3 /\ Applied = 48 /\ f.seats.last = 4)
NoSameMembers == ~(cfg.rotation = 4 /\ Applied = 48 /\ f.seats.last = 1 /\ f.seats.source = 2)
NoBeforeCommitCut == ~(RotationOpen /\ Applied = 44)
NoAfterCommitCut == ~(RotationOpen /\ Applied = 45)
NoLiveRotation == ~(Rotating /\ f.seats.cut = "live" /\ Applied = 49)
NoSavedRotation == ~(Rotating /\ f.seats.cut = "saved" /\ Applied = 49)
NoFrozenSeats == ~(Boundary /\ Applied = 44 /\ f.seats.queued = 2 /\ f.seats.updates = 0)
NoLowSnapshot == ~(cfg.rotation = 7 /\ Applied = 49 /\ f.seats.last = 1)
NoStaleBoundary == ~(cfg.rotation = 8 /\ Applied = 45 /\ f.seats.queued = 1)
NoNextStore == ~(cfg.rotation = 8 /\ Applied = 48 /\ f.seats.last = 3)
NoSecondRetry == ~(cfg.rotation = 9 /\ Applied = 49 /\ f.seats.last = 3)
NoStaleAgain == ~(cfg.rotation = 10 /\ Applied = 49 /\ f.seats.last = 1 /\ f.seats.active = 3)
NoRefreshedSigners == ~(cfg.rotation = 10 /\ Applied = 50 /\ f.seats.last = 3)
NoPendingSnapshot == ~(Boundary /\ RotationOpen /\ Applied = 44 /\ SnapshotMode = 7)
NoCommittedSnapshot == ~(Boundary /\ RotationOpen /\ Applied = 45 /\ SnapshotMode = 8)
NoLiveStoreRetry == ~(cfg.rotation = 13 /\ Applied = 51 /\ f.seats.cut = "live" /\ f.seats.last = 3)
NoSavedStoreRetry == ~(cfg.rotation = 18 /\ Applied = 51 /\ f.seats.cut = "saved" /\ f.seats.last = 3)
NoIncludedAtLimit == ~(AtSnapshotLimit /\ c.included.height = 42 /\ c.final.height = 41)
NoFinalAtLimit == ~(AtSnapshotLimit /\ c.final.height = 42 /\ c.matched.height = 41)
NoMatchedAtLimit == ~(AtSnapshotLimit /\ c.matched.height = 42 /\ c.candidate.height = 41)
NoAdoptedAtLimit == ~(AtSnapshotLimit /\ c.candidate.height = 42 /\ c.cuts[12].height = 41)
NoFallbackRelease == ~(Boundary /\ Applied = 54 /\ f.seats.last = 1)
NoCandidateRelease == ~(Boundary /\ Applied = 54 /\ f.seats.last = 3)
NoLiveRelease == ~(Boundary /\ Applied = 54 /\ f.seats.cut = "live")
NoSavedRelease == ~(Boundary /\ Applied = 54 /\ f.seats.cut = "saved")
NoPendingAnchor == ~(RotationOpen /\ Applied = 53 /\ c.cuts[12].height = 41 /\ c.matched.height = 42)
NoPersistedAnchor == ~(RotationOpen /\ Applied = 54 /\ c.cuts[13].height = 42 /\ CommitteeHeight = 53)
NoRestoredLimit == ~(AtSnapshotLimit /\ Applied = 54 /\ c.included.height = 42 /\ ~Within(55,c.final))
NoSecondIncluded == ~(AtSnapshotLimit /\ c.included.height = 43 /\ c.final.height = 42)
NoSecondFinal == ~(AtSnapshotLimit /\ c.final.height = 43 /\ c.matched.height = 42)
NoSecondMatch == ~(AtSnapshotLimit /\ c.matched.height = 43 /\ c.candidate.height = 42)
NoLiveResume == ~(Applied = 55 /\ f.seats.cut = "live" /\ f.seats.last = 1)
NoSavedResume == ~(Applied = 55 /\ f.seats.cut = "saved" /\ f.seats.last = 3)
NoFirstBondSet == ~(StakeSwitch /\ Applied = 45 /\ f.seats.post.full = 128 /\ f.seats.updates = 6)
NoQueuedBonds == ~(StakeSwitch /\ Applied = 46 /\ f.seats.last = 6 /\ f.seats.active = 7)
NoBondedSigners == ~(StakeSwitch /\ Applied = 47 /\ f.seats.last = 7 /\ f.seats.quorum = 6)
NoMaximumUpdate == ~(cfg.rotation = 27 /\ Applied = 54 /\ f.seats.queued = 6 /\ f.seats.updates = 6)
NoEqualStake == ~(cfg.rotation = 28 /\ Applied = 54 /\ f.seats.queued = 7 /\ f.seats.updates = 0)
NoLaterStakePin == ~(StakeSwitch /\ Decided = 54 /\ Applied = 53 /\ c.cuts[13].height = 42
                     /\ c.final.height = 43 /\ c.matched = c.final)
NoBriefFallback == ~(cfg.rotation = 27 /\ Applied = 56 /\ f.seats.last = 6 /\ f.seats.active = 7)
NoCandidateReturn == ~(cfg.rotation = 27 /\ Applied = 57 /\ f.seats.last = 7)
NoDeferredFallback == ~(cfg.rotation = 28 /\ Applied = 57 /\ f.seats.last = 6)
NoVacatedSeat == ~(SeatTurnover /\ f.seats.post.live = OpenSeat /\ f.seats.post.seats = OriginalBonds)
NoEqualReplacement == ~(cfg.rotation = 29 /\ Absolute(Applied) = 255 /\
                        f.seats.post.live = ReplacedBond /\ f.seats.post.seats = OriginalBonds)
NoPairUpdate == ~(cfg.rotation = 29 /\ Absolute(Applied) = 256 /\ f.seats.updates = 2)
NoBoundaryRegistration == ~(cfg.rotation = 30 /\ Absolute(Applied) = 256 /\
                             f.seats.post.live = ReplacedBond /\ f.seats.post.seats = OpenSeat)
NoBoundaryExit == ~(cfg.rotation = 31 /\ Absolute(Applied) = 256 /\
                     f.seats.post.live = OpenSeat /\ f.seats.post.seats = OriginalBonds)
NoOldSigner == ~(cfg.rotation = 29 /\ Absolute(Applied) = 257 /\ f.seats.last = 7 /\ f.seats.active = 8)
NoNewSigner == ~(cfg.rotation = 29 /\ Absolute(Applied) = 258 /\ f.seats.last = 8)
NoVacancyFallback == ~(cfg.rotation = 30 /\ Absolute(Applied) = 260 /\ f.seats.last = 6)
NoExitingSigner == ~(cfg.rotation = 31 /\ Absolute(Applied) = 260 /\ f.seats.last = 7 /\
                      f.seats.post.live = ReplacedBond)
NoStableRefresh == ~(cfg.rotation = 32 /\ Absolute(Applied) = 384 /\
                     f.seats.post.full = 384 /\ f.seats.updates = 0)
NoFallbackRefresh == ~(cfg.rotation = 33 /\ Absolute(Applied) = 384 /\ f.seats.updates = 5)
NoDeferredPair == ~(cfg.rotation = 34 /\ Absolute(Applied) = 384 /\ f.seats.updates = 2)
NoLastFallback == ~(cfg.rotation = 33 /\ Absolute(Applied) = 385 /\
                    f.seats.last = 6 /\ f.seats.active = 8)
NoLastOriginal == ~(cfg.rotation = 34 /\ Absolute(Applied) = 385 /\
                    f.seats.last = 7 /\ f.seats.active = 8)
NoContinuedSeat == ~(cfg.rotation = 32 /\ Absolute(Applied) = 388 /\ f.seats.last = 8)
NoRecoveredSeat == ~(cfg.rotation = 33 /\ Absolute(Applied) = 388 /\ f.seats.last = 8)
NoDeferredSeat == ~(cfg.rotation = 34 /\ Absolute(Applied) = 388 /\ f.seats.last = 8)
NoCompoundedFee == ~(MissRelease /\ f.seats.post.bond.count = 20 /\
                     f.seats.post.bond.eff = 1620 /\ f.seats.post.bond.paid = 380)
NoReleaseAtStore == ~(cfg.rotation = 35 /\ Absolute(Applied) = 256 /\
                      f.seats.post.bit /\ f.seats.post.bond.count = 0 /\
                      f.seats.post.bond.eff = 1458 /\ f.seats.queued = 6)
NoReducedPower == ~(cfg.rotation = 36 /\ Absolute(Applied) = 256 /\
                    f.seats.post.bond.count = 29 /\ f.seats.queued = 1620 /\ f.seats.updates = 1)
NoLateRelease == ~(cfg.rotation = 36 /\ Absolute(Applied) = 257 /\
                   ~f.seats.post.bond.held /\ f.seats.active = 1620 /\ f.seats.updates = 0)
NoUnmappedMiss == ~(cfg.rotation = 35 /\ Absolute(Applied) = 258 /\
                    f.seats.last = 6 /\ f.seats.post.missed /\ ~f.seats.post.bit)
NoIneligibleKey == ~(cfg.rotation = 35 /\ Absolute(Applied) = 259 /\ ~f.seats.post.missed)
NoReducedSigner == ~(cfg.rotation = 36 /\ Absolute(Applied) = 260 /\
                     f.seats.last = 1620 /\ f.seats.post.missed /\ ~f.seats.post.bit)
NoRetakenFallback == ~(cfg.rotation = 37 /\ Absolute(Applied) = 383 /\
                       f.seats.last = 6 /\ f.seats.post.bond.held /\
                       f.seats.post.seats.stake = 6000)
NoRetainedWeight == ~(cfg.rotation = 38 /\ Absolute(Applied) = 383 /\
                      f.seats.last = 1620 /\ f.seats.post.bond.eff = 1500)
NoRestoredWeight == ~(cfg.rotation = 38 /\ Absolute(Applied) = 384 /\
                       f.seats.queued = 1500 /\ f.seats.updates = 1)
NoRestoredGroup == ~(cfg.rotation = 37 /\ Absolute(Applied) = 384 /\
                      f.seats.queued = 1500 /\ f.seats.updates = 6)
NoPendingRetake == ~(cfg.rotation = 37 /\ Absolute(Applied) = 385 /\
                     f.seats.last = 6 /\ f.seats.active = 1500)
NoRestoredQuorum == ~(MissReturn /\ Absolute(Applied) = 386 /\
                      f.seats.last = 1500 /\ f.seats.quorum = 6000)
NoSharedCharge == ~(cfg.rotation = 39 /\ Absolute(Applied) = 128 /\
                    f.seats.last = 6 /\ f.seats.post.bond.count = 10 /\
                    f.seats.post.seats.stake = 7800 /\ f.seats.queued = SharedReduced)
NoSeatedObserver == ~(cfg.rotation = 40 /\ Absolute(Applied) = 128 /\
                      f.seats.post.bond.held /\ f.seats.post.bond.count = 0 /\
                      f.seats.queued = 2000)
NoContinuedCount == ~(cfg.rotation = 39 /\ Absolute(Applied) = 131 /\
                      f.seats.last = SharedReduced /\ f.seats.post.bond.count = 13)
NoLastFallbackParent == ~(cfg.rotation = 40 /\ Absolute(Applied) = 130 /\
                          f.seats.last = 2000 /\ ~f.seats.post.bit)
NoFirstCandidateMiss == ~(cfg.rotation = 40 /\ Absolute(Applied) = 131 /\
                          f.seats.post.bit /\ f.seats.post.bond.count = 1)
NoSharedReset == ~(cfg.rotation = 39 /\ Absolute(Applied) = 134 /\
                  f.seats.post.bond.count = 0 /\ f.seats.post.bond.eff = 1800)
NoCandidateReset == ~(cfg.rotation = 40 /\ Absolute(Applied) = 134 /\
                     f.seats.post.bond.count = 0 /\ f.seats.post.bond.eff = 2000)
NoDelayedReset == ~(cfg.rotation = 39 /\ Absolute(Applied) = 134 /\
                   f.seats.post.missed /\ f.seats.post.bond.count = 16)
NoMissAfterReset == ~(cfg.rotation = 40 /\ Absolute(Applied) = 135 /\
                     f.seats.post.bond.count = 1)
NoLateCharge == ~(cfg.rotation = 39 /\ Absolute(Applied) = 139 /\
                 f.seats.post.bond.count = 0 /\ f.seats.post.bond.eff = 1620 /\
                 f.seats.post.seats.stake = 7800 /\ f.seats.last = SharedReduced)
NoUnconfirmedReturn == ~(cfg.rotation = 40 /\ Absolute(Applied) = 140 /\
                        f.seats.post.bond.count = 10 /\ f.seats.post.bond.eff = 1800 /\
                        f.seats.post.seats.stake = 8000)
NoRolledBackFee == ~(MissRetry /\ Absolute(Applied) = 256 /\ f.seats.post.bond.held /\
                     f.seats.post.bond.count = 29 /\ f.seats.post.height = 255 /\ f.seats.queued = 6)
NoSecondRollback == ~(cfg.rotation = 44 /\ Absolute(Applied) = 257 /\
                      f.seats.post.height = 255 /\ f.seats.post.bond.paid = 380)
NoChargedRetry == ~(cfg.rotation = 41 /\ Absolute(Applied) = 257 /\
                    ~f.seats.post.bond.held /\ f.seats.post.bond.paid = 542)
NoResetOnRetry == ~(cfg.rotation = 42 /\ Absolute(Applied) = 257 /\
                    f.seats.post.bond.count = 0 /\ f.seats.queued = 1620 /\ f.seats.active = 6)
NoDeferredCharge == ~(cfg.rotation = 43 /\ Absolute(Applied) = 258 /\ f.seats.last = 6 /\
                      f.seats.post.bit /\ f.seats.post.full = 258 /\ ~f.seats.post.bond.held)
NoRestoredAfterRetry == ~(cfg.rotation = 44 /\ Absolute(Applied) = 260 /\ f.seats.last = 1620)
NoTemporaryFallback == ~(cfg.rotation = 42 /\ Absolute(Applied) = 258 /\
                         f.seats.last = 6 /\ f.seats.active = 1620 /\ f.seats.post.full = 257)
============================================================================
