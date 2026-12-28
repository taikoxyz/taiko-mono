------------------------- MODULE RotationTrace -------------------------
EXTENDS Etna, TLC, TraceData
VARIABLE history

\* The contract and votes project the same four uninterrupted schedules.
\* Step 59 identifies the open cut at 128 or 137 in snapshot replays.
RotationScenario == IF TraceScenario = "SnapshotVote" THEN "SnapshotBoundary" ELSE TraceScenario
RotationSample(step) ==
    LET r == f.seats
        saved == IF RotationOpen THEN r.response ELSE r
        source == IF RotationOpen /\ Applied = Decided THEN saved.source ELSE r.source
        calls == IF step = InterruptHeight /\ r.cut = "live" THEN 1 ELSE 0
        anchor == c.cuts[Applied-41]
        peer == IF step \notin {56,57,60,61} THEN 0
                ELSE IF c.final = c.included /\ Within(Applied+1,c.included) THEN 1 ELSE 2
        blocked == IF step \in {53,54,55,56,60} /\ ~Within(Applied+1,c.final) THEN 1 ELSE 0
    IN <<cfg.rotation, step, Applied, CommitteeHeight, r.last, r.active, r.queued,
         source, saved.updates, r.changed, saved.quorum, TotalPower(saved.last), calls,
         inbox.start, anchor.height, anchor.pin, cfg.limit>>
       \o (IF Boundary THEN <<c.included.height, c.final.height, c.matched.height, peer, blocked>>
           ELSE <<>>)
SnapshotSample ==
    LET h == Absolute(Applied)
        post == f.seats.post
    IN <<cfg.rotation, h, IF BlockStartSucceeds(h) THEN 1 ELSE 0,
         post.full, post.height, post.seats.stake, post.seats.members,
         f.seats.source, f.seats.queued, f.seats.updates>>
\* Compare the two ABCI decisions that select the signers for 139 and 140.
\* At 137, step 1 has matched the next landing, step 2 still uses the old one.
StakeSample ==
    LET anchor == c.cuts[Applied-41]
        step == IF Applied = 55 THEN 3 ELSE IF c.matched.height = 43 THEN 1 ELSE 2
    IN <<cfg.rotation, step, Absolute(Applied), Absolute(c.matched.height),
         Absolute(anchor.height), MinimumAt(anchor), f.seats.queued, f.seats.updates>>
\* Only the voting projection samples L1 and trust changes at the full suffix.
\* The raw contract projection still takes one observation per committed block.
Samples ==
    CASE StakeSwitch ->
            IF Applied' > Applied /\ Applied' \in {54,55} THEN Append(history, StakeSample')
            ELSE history
      [] (~RotationOpen /\ RotationOpen') \/
         (CommitteeHeight' > CommitteeHeight /\ CommitteeHeight' >= 44) ->
            Append(history, IF TraceScenario = "SnapshotBoundary" THEN SnapshotSample'
                            ELSE RotationSample(IF ~RotationOpen THEN Applied
                                                ELSE IF Boundary THEN 59 ELSE 50)')
      [] AtSnapshotLimit /\ TraceScenario # "SnapshotBoundary" ->
            LET first == IF Applied = 53 THEN 56 ELSE 60
            IN CASE c'.included # c.included -> Append(history, RotationSample(first)')
                 [] c'.final # c.final -> Append(history, RotationSample(first+1)')
                 [] c'.matched # c.matched -> Append(history, RotationSample(first+2)')
                 [] OTHER -> history
      [] OTHER -> history
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit == Init /\ history = <<>>
TraceNext ==
    /\ Applied < RotationTip /\ Next
    /\ Decided' <= Applied + 1 /\ ~c'.waitedForRecord /\ view'.at101 = "h101"
    \* The ABCI fixture completes the whole poll either side of Commit.
    /\ StakeSwitch /\ PendingStakeSwitch /\ Applied' > Applied => c.included = c.matched
    /\ history' = Samples
    /\ Compatible'
Report ==
    IF Applied = RotationTip /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
==========================================================================
