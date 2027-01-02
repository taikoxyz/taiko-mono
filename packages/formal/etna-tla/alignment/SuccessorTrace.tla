------------------------- MODULE SuccessorTrace -------------------------
EXTENDS SuccessorSteps, TLC, TraceData
VARIABLE history

Observation ==
    <<SeenA,SeenB,LiveB,embedded,MissBit,Mask(f.votes[43]),Mask(f.precommits[43]),
      Decided,Applied>>
Sample(event) ==
    IF event = 0 THEN UNCHANGED history
    ELSE history' = Append(history, <<cfg.b42,route,delivery,event>> \o Observation')
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))

TraceInit == SuccessorStart /\ history = <<>> /\ Compatible
TraceNext == SuccessorStep(Sample) /\ Compatible'
Report ==
    IF Applied = 43 /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
========================================================================
