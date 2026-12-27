--------------------------- MODULE LateTrace ---------------------------
EXTENDS LateInputs, TLC, TraceData
VARIABLE history

\* B runs its local application immediately on delivery. A can learn
\* the decision before it has the full block to apply.
Observation == LateColumns(IF f.received = "none" THEN 41 ELSE 42,0)
Sample(event) == history' = Append(history, <<cfg.b42,route,event>> \o Observation')
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))

TraceInit == LateStart /\ history = <<>> /\ Compatible

TraceNext ==
    /\ Applied = 41 /\ Next /\ Schedule /\ UNCHANGED route
    /\ IF LateEvent = 0 THEN UNCHANGED history ELSE Sample(LateEvent)
    /\ Compatible'
Report ==
    IF Applied = 42 /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
========================================================================
