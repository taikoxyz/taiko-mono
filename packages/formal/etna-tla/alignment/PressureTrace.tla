------------------------- MODULE PressureTrace -------------------------
EXTENDS PressureSteps

Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceNext ==
    /\ PressureStep
    /\ Compatible'

Report ==
    IF Applied = 44 /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
========================================================================
