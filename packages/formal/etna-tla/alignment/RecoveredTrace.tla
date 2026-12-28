-------------------------- MODULE RecoveredTrace --------------------------
EXTENDS Etna, TLC, TraceData
VARIABLE history

\* Follow the poll path to Install in the shared model. The ABCI fixture
\* starts at InitChain. It observes neither the old process nor the operator.
\* Model 41 and 42 are the retained height 6 and the first new block 7.
\* Install already sets c.final to Origin. The zero in row 1 represents
\* the ABCI worker before its first poll, outside the shared model.
Mode == CASE cfg.fault = "none" -> 1 [] cfg.fault = "startEL" -> 2 [] cfg.fault = "startComet" -> 3
Bit(b) == IF b THEN 1 ELSE 0
Sample(step, result) ==
    <<Mode, step, s.domain, Applied - 35,
      IF step = 1 THEN 0 ELSE TrustTarget.height - 35,
      Bit(c.matched = Origin), Bit(Trusted), Bit(c.revoked), result>>

Complete == Recovered /\ (c.revoked \/ Applied >= 42)
TraceInit == Init /\ history = <<>>
TraceNext ==
    /\ ~Complete /\ Next
    /\ s'.source \in {"none","poll"} /\ s'.phase # "invalid"
    /\ history' =
        CASE ~Recovered' -> history
          [] ~Recovered -> Append(history, Sample(1,1)')
          [] ~c.waitedForRecord /\ c'.waitedForRecord -> Append(history, Sample(2,2)')
          [] c'.revoked -> Append(history, Sample(3,4)')
          [] c'.matched # c.matched -> Append(history, Sample(3,3)')
          [] Applied' = 42 -> Append(history, Sample(4,5)')
          [] OTHER -> history
    /\ Exporting \/ \E log \in Logs :
         Len(history') <= Len(log) /\ history' = SubSeq(log,1,Len(history'))

Report ==
    IF Complete /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
============================================================================
