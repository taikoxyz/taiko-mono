--------------------------- MODULE DevnetTrace ---------------------------
EXTENDS Etna, TLC, TraceData
VARIABLE history

\* Observe only stable committed cuts. The abstract tip refines both the
\* durable ABCI height and the canonical EL height at these cuts. A restart
\* that restores the identical state is a stutter in this projection.
Plateau ==
    LET anchor == c.cuts[Applied-41]
    IN <<Absolute(Applied), Absolute(CommitteeHeight), Absolute(Applied),
         Absolute(anchor.height), Absolute(c.included.height), Absolute(c.final.height),
         Absolute(c.matched.height), cfg.limit, IF Within(Applied+1, c.final) THEN 0 ELSE 1,
         Absolute(inbox.records[c.matched.height].parent)>>

TraceInit == Init /\ cfg.rotation = 7 /\ history = <<>>
Advance ==
    /\ CommitteeHeight < RotationTip /\ Next
    /\ Decided' <= Applied + 1 /\ ~c'.waitedForRecord /\ view'.at101 = "h101"
    /\ history' = IF CommitteeHeight' > CommitteeHeight /\ CommitteeHeight' >= 53
                  THEN Append(history, Plateau') ELSE history

\* At 137, sample the same cut after restarting the EL and again after
\* restoring the app from the retained checkpoint. The fixture checks the
\* intermediate stores. No extra protocol transitions are assumed here.
TraceNext ==
    /\ IF CommitteeHeight = 54 /\ Len(history) < 4
       THEN UNCHANGED vars /\ history' = Append(history, Plateau)
       ELSE Advance
    /\ Exporting \/ \E log \in Logs :
           Len(history') <= Len(log) /\ history' = SubSeq(log,1,Len(history'))
Report ==
    IF CommitteeHeight = RotationTip /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
==========================================================================
