------------------------- MODULE RegistrationTrace -------------------------
EXTENDS Bond, Sequences, TLC, TraceData
VARIABLES mode, st, prefix, history

\* STAKE-4.1-13a, RECOV-8-34/59, FORF-4.4-2/16/21. Four common bonds.
\* Keys 5 and 6 are the old and fresh registrants. Each key lookup and the
\* holder of seat 4 use id+1, or zero for absence. Track id 4's balance,
\* exit and lifetime flag even when the discarded id is issued again.
Keep == mode \in {1,3}
Rate == IF mode <= 2 THEN 1000 ELSE 10000
RecoveryTime == 1760100000
Deadline == IF Keep THEN RecoveryTime ELSE RecoveryTime-1
Bit(b) == IF b THEN 1 ELSE 0
Base == [height |-> 100, gen |-> 0, count |-> 4, target |-> 0, fresh |-> 0,
         seat |-> 0, flag |-> FALSE, exit |-> 0, principal |-> 0, sink |-> 0, escrow |-> 40]

Issue(s,old) ==
    LET id == s.count+1
    IN [s EXCEPT !.count = id, !.seat = id, !.escrow = @+10,
                 !.target = IF old THEN id ELSE @, !.fresh = IF old THEN @ ELSE id,
                 !.principal = IF id = 5 THEN 10 ELSE @]

\* The DAO first checks id 4 and key 5 at a landed checkpoint. Authorization,
\* power checks and L1 delivery are inputs, not staking contract checks.
Deliver(s,t) ==
    LET charge == Deduction(s.principal,Rate)
    IN IF s.target = 5 /\ ~s.flag /\ s.principal > 0 /\ t <= Deadline
       THEN [s EXCEPT !.flag = TRUE, !.exit = s.height, !.seat = 0,
                      !.principal = @-charge, !.sink = @+charge, !.escrow = @-charge]
       ELSE s

Initial ==
    /\ mode \in 1..4 /\ (Exporting => mode \in {1,4})
    /\ st = Base /\ prefix = Base /\ history = <<>>

Advance ==
    /\ Len(history) < 6 /\ UNCHANGED mode
    /\ LET i == Len(history)+1
           next == [st EXCEPT !.height = @+1]
           resumed == [next EXCEPT !.gen = @+1]
       IN \* When id 4 was issued above c, assume the covering landing has
          \* been voided and require expiry before R as the DAO's gate.
          /\ i = 4 => prefix.target = 5 \/ Deadline < RecoveryTime
          /\ st' = CASE i = 1 -> IF Keep THEN Issue(st,TRUE) ELSE st
                     [] i = 2 -> IF Keep THEN next ELSE Issue(next,TRUE)
                     [] i = 3 -> Deliver(next,RecoveryTime-1200)
                     [] i = 4 -> prefix
                     [] i = 5 -> IF Keep THEN Deliver(resumed,RecoveryTime) ELSE resumed
                     [] OTHER -> Issue(st,FALSE)
          /\ prefix' = IF i = 1 THEN st' ELSE prefix
          /\ history' = Append(history,
               <<mode,i,Bit(Keep),Deadline,Rate,st'.height,st'.gen,st'.count,st'.target,
                 st'.fresh,st'.seat,Bit(st'.flag),st'.exit,st'.principal,st'.sink,st'.escrow>>)
    /\ Exporting \/ \E log \in Logs :
          Len(history') <= Len(log) /\ history' = SubSeq(log,1,Len(history'))

RegistrationOrder ==
    LET i == Len(history)
        registered == i \in 2..3 \/ (i > 0 /\ Keep)
        charged == i = 3 \/ (i >= 5 /\ Keep)
        fee == IF charged THEN (IF mode <= 2 THEN 1 ELSE 10) ELSE 0
    IN /\ st.height = CASE i = 3 -> 102 [] i = 2 \/ i >= 5 -> 101 [] OTHER -> 100
       /\ st.gen = Bit(i >= 5)
       /\ st.count = 4 + Bit(registered) + Bit(i = 6)
       /\ st.target = 5 * Bit(registered)
       /\ st.fresh = IF i = 6 THEN 5+Bit(Keep) ELSE 0
       /\ st.seat = IF i = 6 THEN st.fresh ELSE 5 * Bit(registered /\ ~charged)
       /\ st.flag = charged /\ st.exit = IF charged THEN (IF i = 3 THEN 102 ELSE 101) ELSE 0
       /\ st.principal = 10 * Bit(registered \/ i = 6) - fee
       /\ st.sink = fee /\ st.escrow + st.sink = 10 * st.count
       /\ i = 4 => st = prefix

Report ==
    IF Len(history) = 6 /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history)) ELSE TRUE
=============================================================================
