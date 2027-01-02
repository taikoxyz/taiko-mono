---------------------------- MODULE CatchUpTrace ----------------------------
EXTENDS CatchUpSteps, TLC, TraceData

Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit == CatchUpStart /\ Compatible
TraceNext == CatchUpStep /\ Compatible'
Report ==
    IF Applied = 44 /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
=============================================================================
