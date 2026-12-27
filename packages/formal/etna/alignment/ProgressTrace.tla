--------------------------- MODULE ProgressTrace ---------------------------
EXTENDS CatchUpSteps, TLC, TraceData
VARIABLES schedule, samples, peerFinal, peerMatched, pendingRead

Compatible ==
    Exporting \/ \E log \in Logs :
        Len(samples) <= Len(log) /\ samples = SubSeq(log,1,Len(samples))
TraceInit ==
    /\ CatchUpStart /\ schedule \in 1..4 /\ samples = <<>>
    /\ peerFinal = ParentCut /\ peerMatched = ParentCut /\ pendingRead = FALSE /\ Compatible

\* After the stalled voter catches up, A proposes 133 and B proposes
\* 134. Each proposer embeds its own saved commit from the parent.
Leader(h) == IF h = 45 THEN "A" ELSE "B"
\* A signature may still be in transit when a node commits. Only B
\* proposes 134, so only B's arrivals at 133 feed its LastCommit.
Arrivals(h,node) ==
    IF h = 45 /\ ((schedule = 3 /\ node = "B") \/ (schedule = 4 /\ node = "A"))
    THEN f.precommits[h] \ {"A"} ELSE f.precommits[h]
Embedded(h) == Flag(Arrivals(h-1,Leader(h)))
Output(event) ==
    LET h == IF event <= 7 THEN Applied + 1 ELSE Applied
        mask == IF event = 1 THEN 3 ELSE SeatMask(local,Embedded(h))
        row == <<profile,route,path,schedule,event,h+88,IF Leader(h) = "A" THEN 1 ELSE 2,
                 Applied'+88,Decided'+88,c'.cuts[Applied'-41].height+88,c'.cuts[Decided'-41].height+88,
                 c'.final.height+88,peerFinal'.height+88,
                 (IF pendingRead' THEN c'.final.height ELSE c'.matched.height)+88,
                 peerMatched'.height+88,IF pendingRead' THEN 0 ELSE 1,1,
                 IF event = 1 THEN 0 ELSE Embedded(h),mask,Mask(f'.votes[h]),Mask(f'.precommits[h]),
                 IF Applied' = h THEN Flag(Arrivals(h,"A")) ELSE 0,
                 IF Decided' = h THEN Flag(Arrivals(h,"B")) ELSE 0>>
    IN /\ ledger' = IF event = 6 THEN RosterPost(ledger,mask) ELSE ledger
       /\ local' = IF event = 7 THEN RosterPost(local,mask) ELSE local
       /\ samples' = Append(samples,row \o StakeRow(local'))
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
TraceNext ==
    /\ UNCHANGED schedule
    /\ IF Applied < 44 THEN CatchUpStep /\ UNCHANGED <<samples,peerFinal,peerMatched,pendingRead>>
       ELSE /\ UNCHANGED <<history,path,children,profile,route,ahead>> /\ Next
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
         IF profile = 1 /\ schedule = 3 THEN (IF CommitFirst(44) THEN 4 ELSE 1) ELSE 0
    /\ pendingRead => schedule = 1 /\ Applied = 46 /\ c.matched = ParentCut /\ ~Trusted
    /\ Complete => ~pendingRead /\ Trusted /\ Len(samples) = (IF schedule = 1 THEN 17 ELSE 14)
Report ==
    IF Complete /\ (Exporting \/ samples \in Logs)
    THEN PrintT("ETNA " \o ToString(samples))
    ELSE TRUE
=============================================================================
