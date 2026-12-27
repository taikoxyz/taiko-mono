--------------------------- MODULE ProgressTrace ---------------------------
EXTENDS CatchUpSteps, TLC, TraceData
VARIABLES schedule, samples, peerFinal, peerMatched, pendingRead, commitStage

Compatible ==
    Exporting \/ \E log \in Logs :
        Len(samples) <= Len(log) /\ samples = SubSeq(log,1,Len(samples))
HasInput ==
    Exporting \/ \E log \in Logs :
        Len(log) > 0 /\ SubSeq(log[1],1,4) = <<profile,route,path,schedule>>
TraceInit ==
    /\ CatchUpStart /\ schedule \in 1..10 /\ samples = <<>> /\ commitStage = "none"
    /\ peerFinal = ParentCut /\ peerMatched = ParentCut /\ pendingRead = FALSE /\ HasInput

\* After the stalled voter catches up, A proposes 133 and B proposes
\* 134. Each proposer uses the parent commit in memory at proposal time.
Leader(h) == IF h = 45 THEN "A" ELSE "B"
\* A signature may still be in transit when either node saves its commit.
Arrivals(h,node) ==
    IF h = 45 /\ (((schedule = 3 \/ schedule >= 5) /\ node = "B") \/ (schedule = 4 /\ node = "A"))
    THEN f.precommits[h] \ {"A"} ELSE f.precommits[h]
LiveCommit(status) ==
    Arrivals(45,"B") \cup (IF status \in {"added","replayed"} THEN {"A"} ELSE {})
Embedded(h) == IF h = 45 THEN Flag(f.precommits[44]) ELSE Flag(LiveCommit(commitStage))
\* A fixed commit query for 133 (model height 45). Each local tip can
\* give a different answer until the successor is committed there.
CommitView(node,tip) ==
    CASE tip < 45 -> <<0,0>>
      [] tip = 45 -> <<Flag(Arrivals(45,node)),0>>
      [] tip = 46 -> <<Embedded(46),1>>
OfflineStages == {"acquiring","catchingUp","ready"}
PeerTarget ==
    CASE commitStage = "acquiring" -> 0
      [] commitStage = "catchingUp" -> peerFinal.height+88
      [] OTHER -> peerMatched.height+88
Output(event) ==
    LET h == IF event \in 8..10 THEN Applied ELSE Applied + 1
        empty == event = 1 \/ (event \in 11..16 /\ f.votes[h] = {})
        mask == IF empty THEN 3 ELSE SeatMask(local,Embedded(h))
        row == <<profile,route,path,schedule,event,h+88,IF Leader(h) = "A" THEN 1 ELSE 2,
                 Applied'+88,Decided'+88,c'.cuts[Applied'-41].height+88,c'.cuts[Decided'-41].height+88,
                 c'.final.height+88,peerFinal'.height+88,
                 (IF pendingRead' THEN c'.final.height ELSE c'.matched.height)+88,
                 PeerTarget',IF pendingRead' THEN 0 ELSE 1,IF peerMatched' = Unmatched THEN 0 ELSE 1,
                 IF empty THEN 0 ELSE Embedded(h),mask,Mask(f'.votes[h]),Mask(f'.precommits[h]),
                 IF Applied' = h THEN Flag(Arrivals(h,"A")) ELSE 0,
                 IF Decided' = h THEN Flag(Arrivals(h,"B")) ELSE 0,
                 IF Decided' = 45 /\ commitStage' \notin OfflineStages
                 THEN Flag(LiveCommit(commitStage')) ELSE 0>>
    IN /\ ledger' = IF event = 6 THEN RosterPost(ledger,mask) ELSE ledger
       /\ local' = IF event = 7 THEN RosterPost(local,mask) ELSE local
       /\ samples' = Append(samples,row \o CommitView("A",Applied') \o CommitView("B",Decided')
                                        \o StakeRow(local'))
Silent == UNCHANGED <<ledger,local,samples>>
PeerCanMatch ==
    LET record == Slot257(peerFinal)
    IN /\ Ancestor(peerFinal,chain) /\ record.pin = peerFinal.pin
       /\ record.el = BlockAt(chain,peerFinal.height) /\ record.comet = <<"comet",record.el>>

\* At each boundary the unsigned placeholder leaves consensus at
\* NewHeight. Advance finality before the first real proposal. In the
\* first schedule B sees 129 only as the block is delivered. In the
\* other schedules both workers match each target before preparation.
Refresh(h) ==
    IF c.included.height + cfg.limit < h THEN
        /\ Include /\ UNCHANGED <<peerFinal,peerMatched>> /\ Output(1)
    ELSE IF c.final # c.included THEN
        /\ FinalizeLanding /\ UNCHANGED peerMatched
        /\ peerFinal' = IF h = 45 /\ schedule = 1 THEN peerFinal ELSE c.included
        /\ Silent
    ELSE IF schedule # 1 /\ c.matched # c.final THEN
        /\ ReadRecord /\ c'.matched = c.final /\ peerFinal = c.final
        /\ PeerCanMatch /\ UNCHANGED peerFinal /\ peerMatched' = peerFinal
        /\ Silent
    ELSE /\ Adopt /\ UNCHANGED <<peerFinal,peerMatched>> /\ Silent

\* Hold A's prevote. Release B's quorum prevote at B then A.
\* Each node commits with the votes it received by that step.
Round(h) ==
    /\ UNCHANGED peerMatched
    /\ IF f.votes[h] = {} THEN
           /\ Prevote(Leader(h)) /\ UNCHANGED peerFinal /\ Output(2)
       ELSE IF f.votes[h] = {Leader(h)} THEN
           /\ peerFinal' = c.final /\ Ancestor(peerFinal',chain)
           /\ Prevote(IF Leader(h) = "A" THEN "B" ELSE "A") /\ Output(3)
       ELSE /\ UNCHANGED peerFinal
            /\ CASE f.precommits[h] = {} -> Precommit("B") /\ Output(4)
                 [] f.precommits[h] = {"B"} -> Precommit("A") /\ Output(5)
                 [] Decided < h -> Quorum(h,Arrivals(h,"B")) /\ DecideLater /\ Output(6)
                 [] h = 45 /\ ~f.finalized45 -> Finalize45 /\ Silent
                 [] OTHER -> /\ Quorum(h,Arrivals(h,"A"))
                             /\ (IF h = 45 THEN Commit45 ELSE Apply) /\ Output(7)

\* Once the app stores start at 130, let A observe the new target
\* without its record. This stutters in the shared matched checkpoint.
\* B matches first. A then retries against the same finalized L1 block.
PollAfterCommit ==
    /\ schedule = 1 /\ UNCHANGED peerFinal
    /\ CASE ~pendingRead /\ c.matched = ParentCut ->
              /\ c.final.height = 42 /\ UNCHANGED <<vars,peerMatched>>
              /\ pendingRead' = TRUE /\ Output(8)
         [] pendingRead /\ peerMatched = ParentCut ->
              /\ PeerCanMatch /\ UNCHANGED <<vars,pendingRead>>
              /\ peerMatched' = peerFinal /\ Output(9)
         [] OTHER ->
              /\ pendingRead /\ ReadRecord /\ c'.matched = c.final
              /\ UNCHANGED peerMatched /\ pendingRead' = FALSE /\ Output(10)
\* The prior vote changes neither the decided block nor the saved quorum.
\* Deliver it during NewHeight after the placeholder, or after the signed
\* proposal and B's prevote. The second delivery cannot edit the proposal.
WaitingForLateVote ==
    /\ Applied = 45 /\ Decided = 45 /\ commitStage = "none"
    /\ \/ (schedule = 5 \/ schedule >= 7) /\ c.included.height = 42
       \/ schedule = 6 /\ f.votes[46] = {"B"}
ReceiveLateVote ==
    /\ "A" \in f.precommits[45] /\ "A" \notin Arrivals(45,"B")
    /\ UNCHANGED <<vars,peerFinal,peerMatched,pendingRead>>
    /\ commitStage' = IF f.votes[46] = {} THEN "added" ELSE "ignored"
    /\ Output(11)
\* NewState first reconstructs B's saved quorum. Only a WAL prefix
\* containing the vote can restore it before the round-zero timeout.
Rebuilding == schedule >= 7 /\ commitStage \in ({"added","rebuilt"} \cup OfflineStages)
RebuildCommit ==
    /\ Applied = 45 /\ Decided = 45 /\ f.votes[46] = {}
    /\ UNCHANGED <<vars,peerFinal,pendingRead>>
    \* B reopens the app before attaching the key in schedules 9 and 10.
    \* The first look observes 129 without its landing record. The retry
    \* reads the same finalized block while 130 is still only included.
    /\ CASE commitStage = "added" /\ schedule >= 9 ->
                /\ peerMatched' = Unmatched /\ commitStage' = "acquiring" /\ Output(14)
         [] commitStage = "acquiring" ->
                /\ UNCHANGED peerMatched /\ commitStage' = "catchingUp" /\ Output(15)
         [] commitStage = "catchingUp" ->
                /\ PeerCanMatch /\ peerMatched' = peerFinal /\ commitStage' = "ready" /\ Output(16)
         [] commitStage = "rebuilt" ->
                /\ UNCHANGED peerMatched
                /\ commitStage' = IF schedule \in {8,10} THEN "replayed" ELSE "beforeVote"
                /\ Output(13)
         [] OTHER ->
                /\ peerMatched = peerFinal /\ UNCHANGED peerMatched
                /\ commitStage' = "rebuilt" /\ Output(12)
TraceNext ==
    /\ UNCHANGED schedule
    /\ IF Applied < 44 THEN CatchUpStep /\ UNCHANGED <<samples,peerFinal,peerMatched,pendingRead,commitStage>>
       ELSE /\ UNCHANGED <<history,path,children,profile,route,ahead>> /\ Next
            /\ IF WaitingForLateVote THEN ReceiveLateVote
               ELSE IF Rebuilding THEN RebuildCommit
               ELSE /\ UNCHANGED commitStage
                    /\ IF Applied = 46 THEN PollAfterCommit
                       ELSE /\ UNCHANGED pendingRead
                            /\ IF Within(Applied+1,c.candidate) THEN Round(Applied+1) ELSE Refresh(Applied+1)
    /\ Compatible'

Complete == Applied = 46 /\ c.matched = c.final /\ peerMatched = peerFinal
SignedLedger ==
    /\ Decided <= 44 => CommittedLedger /\ LocalLedger
    /\ Applied >= 44 =>
         /\ peerMatched.height <= peerFinal.height /\ peerFinal.height <= Frontier
         /\ local.height = Applied+88 /\ ledger.height = Decided+88
         /\ local.full = 128 /\ ledger.full = 128
         /\ Applied = Decided => local = ledger /\ f.blocks = chain
         /\ \A h \in 45..46 :
             /\ local.seats = Power(h) /\ ledger.seats = Power(h) /\ Quorum(h,{"B"})
             /\ "B" \in f.votes[h] => Within(h,peerFinal)
             /\ Decided >= h => f.precommits[h] = {"A","B"} /\ Quorum(h,Arrivals(h,"B"))
             /\ Applied >= h => Quorum(h,Arrivals(h,"A"))
    /\ Applied = 46 => local.bond.count =
         IF profile = 1 /\ schedule \in {3,6,7,9} THEN (IF CommitFirst(44) THEN 4 ELSE 1) ELSE 0
    /\ (peerMatched = Unmatched) = (commitStage \in {"acquiring","catchingUp"})
    /\ commitStage \in OfflineStages =>
         /\ schedule \in {9,10} /\ peerFinal = c.final /\ peerFinal.height = 41
         /\ c.included.height = 42 /\ f.precommits[46] = {}
         /\ commitStage = "ready" => peerMatched = peerFinal
    /\ commitStage # "none" =>
         /\ Applied >= 45 /\ Arrivals(45,"B") = {"B"}
         /\ commitStage \in CASE schedule = 5 -> {"added"}
                            [] schedule = 6 -> {"ignored"}
                            [] schedule \in {7,9} -> {"added","rebuilt","beforeVote"} \cup OfflineStages
                            [] schedule \in {8,10} -> {"added","rebuilt","replayed"} \cup OfflineStages
                            [] OTHER -> {}
         /\ Rebuilding => Applied = 45 /\ Decided = 45 /\ f.votes[46] = {}
    /\ pendingRead => schedule = 1 /\ Applied = 46 /\ c.matched = ParentCut /\ ~Trusted
    /\ Complete =>
         /\ ~pendingRead /\ Trusted /\ (commitStage # "none") = (schedule \in 5..10)
         /\ Len(samples) = (CASE schedule \in {9,10} -> 20 [] schedule \in {1,7,8} -> 17
                              [] schedule \in {5,6} -> 15 [] OTHER -> 14)
Report ==
    IF Complete /\ (Exporting \/ samples \in Logs)
    THEN PrintT("ETNA " \o ToString(samples))
    ELSE TRUE
=============================================================================
