---------------------------- MODULE Committee ----------------------------
EXTENDS State, RosterPower

\* B normally aggregates all peers. At 44 in the WAL fixture split off
\* one unit C for a nil prevote. Scaling by two preserves A's share.
Power(h) ==
    IF Recovered /\ h \in 42..43 THEN [A |-> 1, B |-> 0]
    ELSE CASE h = 42 -> [A |-> 1, B |-> cfg.b42]
           [] h = 43 -> cfg.h43
           [] h = 44 -> IF WalMode THEN [A |-> 2, B |-> 2 * cfg.b44 - 1, C |-> 1]
                        ELSE [A |-> 1, B |-> cfg.b44]
           [] h = 45 /\ FirstVote -> [A |-> 1, B |-> 0]
           [] RosterRun /\ h \in 45..46 -> [A |-> 1, B |-> cfg.b44]

Quorum(h, voters) ==
    LET weights == Power(h)
        extra == IF h = 44 /\ WalMode THEN weights.C ELSE 0
        signed == (IF "A" \in voters THEN weights.A ELSE 0)
                + (IF "B" \in voters THEN weights.B ELSE 0)
                + (IF "C" \in voters THEN extra ELSE 0)
    IN 3 * signed > 2 * (weights.A + weights.B + extra)
==========================================================================
