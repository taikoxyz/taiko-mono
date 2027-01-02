------------------------ MODULE PrunedPeerTrace ------------------------
EXTENDS Naturals, Sequences, TLC, TraceData
VARIABLES base, offer, stage, prefix, pending, applied, history

\* Refine the peer availability assumed by StateSync!CatchUp (DATA-5.4-6/8,
\* SYNC-9.1-1/2). This separate store/pool projection starts at genesis.
\* No L1, Etna application, signing or trust decision is inferred here.
\* A stopped operator prunes [1,base). The evidence window covers the
\* whole fixture, so the boundary header and canonical commit survive.
Tip == 6
NextHeight == applied + 1
Limit == IF stage = "full" THEN 0 ELSE IF base <= NextHeight THEN Tip ELSE prefix
\* v0.40.1 excludes peers whose base exceeds the next request. With one
\* such peer and limit zero IsCaughtUp is already true. No timeout fires.
Caught == stage # "full" /\ (Limit = 0 \/ Limit <= NextHeight + 1)
Peek(h) == IF h \in pending THEN h ELSE 0
Observation ==
    LET body == IF stage = "full" THEN 1 ELSE 0
    IN <<IF stage = "full" THEN 1 ELSE base, body, body, 1, 1,
         prefix, Limit, IF Caught THEN 1 ELSE 0, Peek(NextHeight), Peek(NextHeight+1),
         applied, applied>>
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
Sample(event, h, source) ==
    history' = Append(history, <<base,offer,event,h,source>> \o Observation')
TraceInit ==
    /\ base \in 2..Tip /\ offer \in (base-1)..base
    /\ Exporting => base \in 3..4
    /\ stage = "full" /\ prefix = 0 /\ applied = 0 /\ pending = {}
    /\ history = << <<base,offer,1,0,0>> \o Observation >> /\ Compatible
Prune ==
    /\ stage = "full" /\ stage' = "pruned"
    /\ UNCHANGED <<prefix,pending,applied>> /\ Sample(2,0,0)

\* Without one block of overlap the last prefix block is waiting for
\* a successor. The archive then extends to the first retained block.
Advertise ==
    /\ stage = "pruned"
    /\ prefix = 0 \/ (prefix = base-1 /\ NextHeight = prefix /\ pending = {prefix})
    /\ prefix' = IF prefix = 0 THEN offer ELSE base
    /\ UNCHANGED <<stage,pending,applied>> /\ Sample(3,0,0)
\* Deliver each requested range backwards. At K, export archive-first
\* schedules and accept either order when matching independent histories.
Sources(h) == CASE h < base -> {1} [] h > base -> {2}
                   [] OTHER -> IF Exporting THEN {1} ELSE {1,2}
Receive ==
    /\ stage = "pruned"
    /\ UNCHANGED <<prefix,applied>>
    /\ \E h \in NextHeight..Limit :
         /\ h \notin pending /\ (h+1)..Limit \subseteq pending
         /\ pending' = pending \cup {h}
         /\ stage' = IF h = base THEN "overlap" ELSE "pruned"
         /\ \E source \in Sources(h) : Sample(4,h,source)
Duplicate ==
    /\ stage = "overlap" /\ stage' = "pruned"
    /\ UNCHANGED <<prefix,pending,applied>>
    /\ Sample(4,base,3-history[Len(history)][5])
Apply ==
    /\ stage = "pruned" /\ {NextHeight, NextHeight+1} \subseteq pending
    /\ applied' = NextHeight /\ pending' = pending \ {NextHeight}
    /\ UNCHANGED <<stage,prefix>> /\ Sample(5,NextHeight,0)
Reopen ==
    /\ stage = "pruned" /\ applied = Tip-1 /\ stage' = "done"
    /\ UNCHANGED <<prefix,pending,applied>> /\ Sample(6,0,0)
TraceNext ==
    /\ UNCHANGED <<base,offer>>
    /\ Prune \/ Advertise \/ Receive \/ Duplicate \/ Apply \/ Reopen
    /\ Compatible'
\* The joining store advances only from the two previously observed
\* slots. A peer outside the next-height range cannot raise the limit.
Safety ==
    /\ LET row == history[Len(history)] IN
         /\ stage # "full" => SubSeq(row,6,10) = <<base,0,0,1,1>>
         /\ NextHeight < base => row[12] = prefix
         /\ row[3] = 4 /\ row[4] = base /\ stage # "overlap" =>
              LET prev == history[Len(history)-1] IN
              /\ prev[3] = 4 /\ prev[4] = base /\ prev[5] + row[5] = 3
         /\ row[3] = 5 =>
              LET prev == history[Len(history)-1] IN
              /\ <<prev[14],prev[15]>> = <<applied,applied+1>>
              /\ prev[16] + 1 = row[16] /\ prev[17] + 1 = row[17]
    /\ pending \subseteq NextHeight..Tip
    /\ applied < Tip /\ (prefix < base => applied < base-1)
    /\ stage = "done" => pending = {Tip} /\ applied = Tip-1
Report ==
    IF stage = "done" /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
========================================================================
