------------------------- MODULE RestartTrace -------------------------
EXTENDS Etna, TLC, TraceData
VARIABLE history

\* Observe one restart at 43 before A broadcasts a precommit at 44/0.
\* Tens select the stores and checkpoint. Units select the persisted vote.
Family ==
    CASE s.stores = "same" -> IF c.final.height = 42 THEN 2 ELSE 1
      [] s.stores = "rebuilt" -> IF cfg.b44 = 0 THEN 3 ELSE 4
      [] s.stores = "uncertain" -> 5
Mode == 10 * Family + s.restartStep

\* Missing signing history is an operator stop. The implementation case
\* uses an absent file. Saved still remembers the historical vote.
Gate ==
    IF s.phase = "live" \/ ENABLED Activate THEN 1
    ELSE IF Family = 5 THEN 3
    ELSE IF ~Trusted THEN 0 ELSE 2
Row(step) ==
    LET phase == IF Trusted THEN 2 ELSE IF step = 2 THEN 1 ELSE 0
        reply == CASE s.reply = "saved" -> 1 [] s.reply = "refused" -> 2 [] OTHER -> 0
    IN <<Mode, step, Applied, phase, IF phase = 0 THEN 0 ELSE c.final.height,
         Gate, IF Family = 5 THEN 0 ELSE Saved, reply>>

\* If a block arrives before the record, carry the last observed trust phase.
Rows ==
    CASE s'.stores # s.stores -> Append(history, Row(1)')
      [] c'.matched.height > c.matched.height -> Append(history, Row(3)')
      [] Applied' > Applied ->
            LET old == history[Len(history)]
            IN Append(history, [Row(4)' EXCEPT ![4] = old[4], ![5] = old[5]])
      [] s'.request # s.request /\ s'.request = "same" -> Append(history, Row(5)')
      [] s'.request # s.request /\ s'.request = "nil" -> Append(history, Row(6)')
      [] s'.request # s.request /\ s'.request = "prevote" -> Append(history, Row(7)')
      [] OTHER -> history

Complete ==
    CASE s.stores = "running" -> FALSE
      [] s.stores = "same" -> s.reply = "saved"
      [] s.stores = "rebuilt" /\ cfg.b44 = 0 -> Trusted
      [] OTHER -> Applied = 44 /\ Trusted /\ (s.phase = "live" \/ s.stores = "uncertain")
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))

TraceInit ==
    /\ Init /\ cfg.fault = "none" /\ history = <<>>
TraceNext ==
    /\ ~Complete
    /\ \/ /\ Next /\ ~c'.waitedForRecord /\ "A" \notin f'.precommits[44]
          /\ IF s'.stores = "running"
             THEN /\ Decided' <= 43 /\ UNCHANGED <<history, c.matched>>
             ELSE /\ IF s.stores = "running"
                     THEN /\ Applied = 43 /\ c.included = c.final
                          /\ s'.stores # "same" => c.final.height = 40
                          /\ s'.stores = "same" => cfg.b44 = 0
                          /\ s'.stores = "uncertain" => cfg.b44 = 3
                     ELSE UNCHANGED <<c.included, c.final, s.step>>
                  /\ history' = Rows
       \* A missing slot 257 reply stutters in Spec. Observe it at most
       \* once, immediately after reopen, before the successful read.
       \/ /\ Len(history) = 1 /\ UNCHANGED vars
          /\ history' = Append(history, Row(2))
    /\ Compatible'

Report ==
    IF Complete /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
========================================================================
