-------------------------- MODULE PeerGapTrace --------------------------
EXTENDS Naturals, Sequences, TLC, TraceData
VARIABLES gap, cut, route, phase, pending, checked, disk, applied, history

\* DATA-5.4-6/8 and SYNC-9.1-1/2. Project the availability assumed by
\* StateSync!CatchUp. The caller holds the pool open, without inferring
\* Etna trust or a reactor handoff from the pool's caught-up heuristic.
\* A signed chain ends at 6. Bodies through gap-1 are already applied.
\* Source bits are 1 departing, 2 lagging, 4 pruned, 8 new archive.
Tip == 6
Recovery == IF route = 1 THEN 2 ELSE 8
Eligible == CASE phase \in {"ask","old"} -> 1
              [] phase \in {"lost","short"} -> 0
              [] OTHER -> Recovery
\* While the pool still needs gap, the suffix peer beginning at gap+1
\* cannot raise the maximum. It can answer a request for the overlap
\* once the replacement has extended its range to that height.
Limit == CASE phase = "lost" -> gap-2
           [] phase = "short" -> gap-1
           [] phase \in {"ask","old","retry","body"} -> gap
           [] disk < gap -> gap+1
           [] OTHER -> Tip
Slot(h) == IF h \in pending THEN h ELSE 0
StateRow == <<Eligible,Limit,IF Limit <= disk+2 THEN 1 ELSE 0,
              Slot(disk+1),Slot(disk+2),disk,checked,disk,applied>>
Sample(event,h,source) ==
    history' = Append(history, <<gap,cut,route,event,h,source>> \o StateRow')
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))

TraceInit ==
    /\ gap \in 3..4 /\ cut \in 0..1 /\ route \in 1..2
    /\ Exporting => (gap = 3 <=> cut+1 = route)
    /\ phase = "ask" /\ pending = {} /\ checked = 0
    /\ disk = gap-1 /\ applied = disk
    /\ history = << <<gap,cut,route,1,gap,1>> \o StateRow >> /\ Compatible

\* Drop the only eligible supplier on either side of the first reply.
\* The outstanding requester has reset before the next observation.
Original ==
    /\ cut = 1 /\ phase = "ask" /\ phase' = "old" /\ pending' = {gap}
    /\ Sample(2,gap,1)
Depart ==
    /\ phase = (IF cut = 0 THEN "ask" ELSE "old")
    /\ phase' = "lost" /\ pending' = {} /\ Sample(3,gap,0)
Lag ==
    /\ phase = "lost" /\ phase' = "short"
    /\ UNCHANGED pending /\ Sample(4,gap,0)
Retry ==
    /\ phase = "short" /\ phase' = "retry"
    /\ UNCHANGED pending /\ Sample(1,gap,Recovery)
Refill ==
    /\ phase = "retry" /\ phase' = "body" /\ pending' = {gap}
    /\ Sample(2,gap,Recovery)

\* Requests are grouped by height for service. Both peers answer at
\* the overlap. Each subsequent height is served by the suffix alone.
AskSuccessor ==
    /\ phase \in {"body","next"} /\ phase' = "waiting" /\ UNCHANGED pending
    /\ Sample(1,disk+2,IF phase = "body" THEN Recovery+4 ELSE 4)
Receive ==
    /\ phase = "waiting" /\ pending' = pending \cup {disk+2}
    /\ phase' = IF disk < gap THEN "overlap" ELSE "pair"
    /\ Sample(2,disk+2,IF disk < gap /\ cut = 0 THEN Recovery ELSE 4)
Duplicate ==
    /\ phase = "overlap" /\ phase' = "pair" /\ UNCHANGED pending
    /\ Sample(2,gap+1,IF cut = 0 THEN 4 ELSE Recovery)
Transfer ==
    /\ UNCHANGED <<checked,disk,applied>>
    /\ Original \/ Depart \/ Lag \/ Retry \/ Refill \/ AskSuccessor \/ Receive \/ Duplicate

Verify ==
    /\ phase = "pair" /\ {disk+1,disk+2} \subseteq pending
    /\ phase' = "verified" /\ checked' = disk+1
    /\ UNCHANGED <<pending,disk,applied>> /\ Sample(5,checked',0)
Save ==
    /\ phase = "verified" /\ phase' = "stored"
    /\ disk' = checked /\ pending' = pending \ {checked}
    /\ UNCHANGED <<checked,applied>> /\ Sample(6,disk',0)
Apply ==
    /\ phase = "stored" /\ phase' = IF disk = Tip-1 THEN "end" ELSE "next"
    /\ applied' = disk /\ UNCHANGED <<pending,disk,checked>> /\ Sample(7,applied',0)
Reopen ==
    /\ phase = "end" /\ phase' = "done"
    /\ UNCHANGED <<pending,disk,checked,applied>> /\ Sample(8,applied,0)
TraceNext ==
    /\ UNCHANGED <<gap,cut,route>>
    /\ Transfer \/ Verify \/ Save \/ Apply \/ Reopen
    /\ Compatible'

GapSafety ==
    LET row == history[Len(history)] IN
    /\ phase \in {"lost","short"} =>
         /\ pending = {} /\ row[7] = 0 /\ row[8] < gap
         /\ applied = gap-1 /\ disk = applied /\ checked = 0
    /\ phase = "retry" => row[6] = row[7] /\ row[6] \in {2,8}
    /\ phase = "body" => pending = {gap} /\ disk = gap-1 /\ checked = 0
    /\ row[4] = 5 => <<row[10],row[11]>> = <<checked,checked+1>>
    /\ row[4] = 6 => disk = checked /\ applied + 1 = disk
    /\ row[4] = 7 => applied = checked /\ applied = disk
    /\ phase = "done" => applied = Tip-1 /\ pending = {Tip}
Report ==
    IF phase = "done" /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
=========================================================================
