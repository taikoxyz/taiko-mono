--------------------------- MODULE CrashTrace ---------------------------
EXTENDS Etna, TLC, TraceData
VARIABLES history, mode

\* Reuse StoreRestore's rebuilt home. Peers have decided 44. Comet has
\* saved that block but only saved state through 43. Begin observing
\* after startup alignment selects the app prefix held by the EL.
Prefix == CASE mode = 91 -> 43 [] mode = 101 -> 44 [] mode = 111 -> 42
Seen(step) == \E i \in 1..Len(history) : history[i][2] = step
Complete == Seen(11) /\ \E i \in 1..Len(history) : history[i][6] = 1
Gate == IF ENABLED Activate THEN 1 ELSE IF Trusted THEN 2 ELSE 0

\* One stock handshake may cover multiple Apply steps. Replaying saved
\* results at 44 advances Comet state without another application call.
Sample(step) ==
    LET done == step = 11 \/ Seen(11)
        check == step \in {9,10} \/ Seen(10)
        calls == Applied' - Prefix
    IN history' = Append(history,
        <<mode, step, Applied', IF Trusted' THEN 2 ELSE 0, c'.matched.height,
          IF check THEN Gate' ELSE 4, Saved', 0, IF done THEN Applied' ELSE 0,
          IF done THEN Decided' ELSE 43, calls, calls>>)
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))

TraceInit ==
    /\ Init /\ s.stores = "rebuilt" /\ s.cleanup = "none" /\ mode \in {91,101,111}
    /\ history = <<>>
    /\ Compatible

TraceNext ==
    /\ ~Complete /\ UNCHANGED mode
    /\ IF history = <<>>
       THEN \/ /\ Next /\ UNCHANGED <<s, c.matched, history>> /\ ~c'.waitedForRecord
               /\ Applied' <= Prefix
            \/ /\ Decided = 44 /\ Applied = Prefix /\ UNCHANGED vars /\ Sample(1)
       ELSE \/ /\ ~Seen(9) /\ UNCHANGED vars /\ Sample(9)
            \/ /\ Seen(9) /\ ~Seen(11)
               /\ IF Applied < Decided
                  THEN Next /\ Apply /\ UNCHANGED <<s, history>>
                  ELSE UNCHANGED vars /\ Sample(11)
            \/ /\ Seen(11) /\ ~Seen(10) /\ UNCHANGED vars /\ Sample(10)
            \* Schedule the checkpoint read outside the handshake.
            \/ /\ Applied = history[Len(history)][3]
               /\ Next /\ ReadRecord /\ ~c'.waitedForRecord /\ Sample(3)
    /\ Compatible'

Report ==
    IF Complete /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
========================================================================
