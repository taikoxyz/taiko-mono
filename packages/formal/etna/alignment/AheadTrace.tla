----------------------------- MODULE AheadTrace -----------------------------
EXTENDS AheadSteps, TLC, TraceData
VARIABLE history

ChildRow ==
    IF children[43].flag = 0 THEN <<0,0,3,0,0,0,Power(42).B>>
    ELSE LET h == IF children[44].flag = 0 THEN 43 ELSE 44
         IN <<h + 88, children[h].flag, children[h].miss,
              Mask(f.votes[h]), Mask(f.precommits[h]), children[h].seen, Power(h).B>>
Observation ==
    LateColumns(PeerHeight,88) \o ChildRow \o StakeRow(ledger)
Sample(event) ==
    IF event = 0 THEN UNCHANGED history
    ELSE history' = Append(history, <<profile, route, ahead, event>> \o Observation')
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))

TraceInit == AheadStart /\ history = <<>> /\ Compatible
TraceNext == AheadStep(Sample) /\ Compatible'
SoloDecisions ==
    \A h \in 43..44 : Decided >= h => f.precommits[h] = {"B"}
Report ==
    IF Applied = 42 /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
=============================================================================
