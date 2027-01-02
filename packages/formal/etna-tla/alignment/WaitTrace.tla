--------------------------- MODULE WaitTrace ---------------------------
EXTENDS WaitInputs, TLC, TraceData
VARIABLES history, route

\* Only the stimulus and Comet's calls cross into the client. Derive the
\* delivery route independently from the decision and A's round-one vote.
DeliveryRoute == IF Decision = "X" THEN 1 ELSE IF p.retry = "none" THEN 3 ELSE 2
Subject(x) == IF x = "X" THEN 1 ELSE 2
VerdictCode(v) == IF v = "nil" THEN 2 ELSE 1
SavedBlock ==
    IF Applied = 41 THEN <<Applied,0,100>>
    ELSE <<Applied,Subject(f.blocks[1]),IF NeedsWitness(f.blocks[1]) THEN Target.number ELSE 100>>
Sample(event,block,result) ==
    history' = Append(history, <<Mode,event,route,Subject(block),result>> \o SavedBlock')

Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit ==
    /\ Init /\ route \in 1..3 /\ history = <<>> /\ Compatible
TraceNext ==
    /\ Applied = 41 /\ Next /\ UNCHANGED route
    /\ CASE p.stage = "checking" /\ p'.stage = "waiting" -> Sample(1,"X",0)
          [] p'.first # p.first -> Sample(2,"X",VerdictCode(p'.first.value))
          [] p'.retry # p.retry -> Sample(2,"Y",VerdictCode(p'.retry))
          [] f.gate # "confirmed" /\ f'.gate = "confirmed" /\ ~f'.ready -> Sample(3,Decision,0)
          [] Applied' = 42 -> Sample(4,Decision,1)
          [] OTHER -> UNCHANGED history
    /\ Compatible'

\* A may learn Y without processing its proposal. Waiting for X cannot
\* create an extra response on the cold path.
Report ==
    IF Applied = 42 /\ route = DeliveryRoute /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
=========================================================================
