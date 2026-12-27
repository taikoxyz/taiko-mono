-------------------------- MODULE BallotTrace --------------------------
EXTENDS Etna, TLC, TraceData
VARIABLE history

Mode == IF cfg.xHeight = 42 THEN 5 ELSE IF cfg.fault = "anchorEL" THEN 6 ELSE 4
VoteCode(x) == CASE x = "none" -> 0 [] x = "X" -> 1 [] x = "nil" -> 2
BallotVerdict ==
    IF p.stage = "checking" THEN 0 ELSE IF ~p.alert THEN 1
    ELSE IF XCut.height > 41 THEN 5 ELSE 6
BallotState ==
    <<Applied, c.final.height, IF Trusted THEN 1 ELSE 0,
      IF c.revoked THEN 1 ELSE 0, BallotVerdict, VoteCode(p.first.value), VoteCode(p.precommit),
      IF p.locked THEN 1 ELSE 0,
      IF p.precommit # "none" THEN 2 ELSE IF p.first.value # "none" THEN 1 ELSE 0>>

Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit ==
    /\ Init /\ CheckpointVote
    /\ history = << <<Mode, 1>> \o BallotState >>
    /\ Compatible
TraceNext ==
    /\ ~BallotDone /\ Next
    \* The poll exposes one result, including any required record read.
    /\ LET step == CASE ~Polled42 /\ Polled42' -> 2
                     [] p'.first # p.first -> 3
                     [] p'.precommit # p.precommit -> 4
                     [] OTHER -> 0
       IN history' = IF step = 0 THEN history ELSE Append(history, <<Mode, step>> \o BallotState')
    /\ Compatible'

Report ==
    IF BallotDone /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
==========================================================================
