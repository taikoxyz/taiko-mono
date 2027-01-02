------------------------- MODULE RestoreTrace -------------------------
EXTENDS Etna, TLC, TraceData
VARIABLES history, mode

\* 61 has the original Comet stores. 71 starts without an owner marker.
\* 81 observes cleanup of a stale marker at handshake return below H-1.
\* The original home replays 43 at handshake. A restored one follows
\* peers after handshake. At 42 cleanup precedes the first waiting poll.
Seen(step) == \E i \in 1..Len(history) : history[i][2] = step
Gate == IF ENABLED Activate THEN 1 ELSE IF Trusted THEN 2 ELSE 0
Row(step, check) ==
    <<mode, step, Applied, IF Trusted THEN 2 ELSE 0, c.matched.height,
      IF check THEN Gate ELSE 4, Saved, IF OwnerMatches THEN 1 ELSE 0, 0>>
Last == history[Len(history)]
Complete == Last[6] = 1
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))

TraceInit ==
    /\ Init
    /\ mode = CASE s.stores = "same" -> 61
                [] s.cleanup = "pending" -> 81
                [] OTHER -> 71
    /\ history = <<Row(1, FALSE)>>
    /\ Compatible

\* At the first poll the original home has already replayed 43.
\* The documented restore procedure removes the WAL directory (71).
\* Mode 81 keeps its marker until the post-handshake status query.
ObserveStep(step) ==
    LET poll == step = 10 \/ Seen(10)
        sample == IF step = 9 \/ poll THEN Row(step, TRUE)' ELSE Row(step, FALSE)'
        \* In the original home, replay completes with Apply. In a copy the
        \* first poll observes completion without replay. Freeze that height.
        atReturn == IF Last[9] = 0 /\ step \in {8,10} THEN Applied' ELSE Last[9]
    IN history' = Append(history, [sample EXCEPT ![9] = atReturn])

TraceNext ==
    /\ ~Complete /\ UNCHANGED mode
    /\ \/ /\ ~Seen(9) /\ UNCHANGED vars /\ ObserveStep(9)
       \/ /\ Seen(9) /\ ~Seen(10)
          /\ IF mode = 81 THEN Next /\ ForgetOlderStores ELSE UNCHANGED vars
          /\ Applied = IF mode = 61 THEN 43 ELSE 42
          /\ ObserveStep(10)
       \/ /\ Next /\ ~c'.waitedForRecord /\ UNCHANGED s
          /\ IF Applied' > Applied
             THEN /\ Seen(9)
                  /\ IF mode = 61 THEN Applied = 42
                     ELSE Seen(10)
                  /\ IF Applied = 42 THEN ObserveStep(8) ELSE ObserveStep(4)
             ELSE IF c'.matched # c.matched
                  THEN ObserveStep(3)
                  ELSE UNCHANGED history
    /\ Compatible'
Report ==
    IF Complete /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
========================================================================
