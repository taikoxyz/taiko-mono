-------------------------- MODULE WithdrawalTrace ---------------------------
EXTENDS Bond, Sequences, TLC, TraceData
VARIABLES mode, st, history

\* STAKE-4.1-27/28 and FORF-4.4-4..6/11..12/16..20. Two bonds of ten
\* units already requested exit at 110. Two messages cite one incident.
\* The controller executes message 1 for bond 1, then message 2 for bond 0.
\* L1 authorization and signal availability are inputs to this comparison.
Route == 1 + ((mode-1) % 4)
Rate == IF mode > 4 THEN 10000 ELSE 1000
Delay == 302529
Maturity == 110 + Delay
Time(h) == 1760000000 + 2*h
Deadline == Time(Maturity)
Bit(v) == IF v THEN 1 ELSE 0

\* Pairs are time slot (before, at, after maturity) and action:
\* 1 early withdrawal, 2 process second, 3 process first, 4 retry second,
\* 5 owner withdrawal, 6 zero-balance withdrawal by a third party.
Calls ==
    LET collect == IF mode \in {5,6} THEN 6 ELSE 5
        reordered == <<<<0,1>>,<<0,2>>,<<0,3>>>>
    IN CASE Route = 1 -> <<<<0,1>>,<<0,3>>,<<1,2>>,<<1,collect>>>>
         [] Route = 2 -> reordered \o <<<<1,4>>,<<1,collect>>>>
         [] Route = 3 -> reordered \o <<<<1,collect>>,<<1,4>>>>
         [] OTHER -> reordered \o <<<<2,4>>,<<2,collect>>>>

\* Bridge status 0 = NEW, 1 = RETRIABLE, 2 = DONE. A failed first
\* invocation saves RETRIABLE. A failed nonfinal retry reverts, including
\* the controller's tentative increment of lastExecutionId.
Deliver(id,h,retry) ==
    LET amount == IF id = 1 THEN st.eff1 ELSE st.eff0
        paid == Deduction(amount, Rate)
        flag == IF id = 1 THEN st.flag1 ELSE st.flag0
        applied == id = st.last+1 /\ Time(h) <= Deadline /\ amount > 0 /\ ~flag
    IN IF applied THEN
          LET next == [st EXCEPT !.last = id, !.sink = @+paid, !.outcome = 1]
          IN IF id = 1 THEN
                [next EXCEPT !.bridge1 = 2, !.eff1 = @-paid, !.flag1 = TRUE]
             ELSE
                [next EXCEPT !.bridge2 = 2, !.eff0 = @-paid, !.flag0 = TRUE,
                             !.exit0 = IF h < @ THEN h ELSE @]
       ELSE IF retry THEN [st EXCEPT !.outcome = 3]
       ELSE IF id = 1 THEN [st EXCEPT !.bridge1 = 1, !.outcome = 2]
       ELSE [st EXCEPT !.bridge2 = 1, !.outcome = 2]

Collect(h,owner) ==
    IF h < st.exit0 + Delay THEN [st EXCEPT !.outcome = 4]
    ELSE IF st.owner0 /\ (owner \/ st.eff0 = 0) THEN
        [st EXCEPT !.owner0 = FALSE, !.received = @+st.eff0, !.eff0 = 0, !.outcome = 1]
    ELSE [st EXCEPT !.outcome = 5]

Initial ==
    /\ mode \in 1..8 /\ (Exporting => mode \in {1,4,6,7})
    /\ st = [bridge1 |-> 0, bridge2 |-> 0, last |-> 0, flag1 |-> FALSE,
             flag0 |-> FALSE, owner0 |-> TRUE, eff0 |-> 10, eff1 |-> 10,
             sink |-> 0, received |-> 0, exit0 |-> 110, outcome |-> 0]
    /\ history = <<>>

Advance ==
    /\ Len(history) < Len(Calls) /\ UNCHANGED mode
    /\ LET step == Len(history)+1
           slot == Calls[step][1]
           action == Calls[step][2]
           h == Maturity-1+slot
       IN /\ action = 4 => st.bridge2 = 1
          /\ st' = CASE action = 3 -> Deliver(1,h,FALSE)
                     [] action \in {2,4} -> Deliver(2,h,action = 4)
                     [] OTHER -> Collect(h,action # 6)
          /\ history' = Append(history,
               <<mode,step,slot,action,st'.outcome,st'.bridge1,st'.bridge2,st'.last,
                 Bit(st'.flag1),Bit(st'.flag0),Bit(st'.owner0),st'.eff0,st'.eff1,
                 st'.sink,st'.received,st'.exit0>>)
    /\ Exporting \/ \E log \in Logs :
         Len(history') <= Len(log) /\ history' = SubSeq(log,1,Len(history'))

\* Independent checkpoints for each route. A forfeiture can still execute
\* at the deadline, but neither after withdrawal nor after expiry.
WithdrawalOrder ==
    LET i == Len(history)
        first == i >= (IF Route = 1 THEN 2 ELSE 3)
        second == (Route = 1 /\ i >= 3) \/ (Route = 2 /\ i >= 4)
        withdrawn == i >= (IF Route \in {1,3} THEN 4 ELSE 5)
        paid == IF mode > 4 THEN 10 ELSE 1
        amount == 10 - Bit(second)*paid
    IN /\ st.flag1 = first /\ st.flag0 = second /\ st.owner0 = ~withdrawn
       /\ st.exit0 = 110 /\ st.last = Bit(first)+Bit(second)
       /\ st.bridge1 = 2*Bit(first)
       /\ st.bridge2 = IF second THEN 2 ELSE Bit(i >= 2 /\ Route # 1)
       /\ st.eff1 = 10-Bit(first)*paid /\ st.sink = paid*st.last
       /\ st.received = Bit(withdrawn)*amount /\ st.eff0+st.received = amount
       /\ st.eff0+st.eff1+st.sink+st.received = 20
       /\ st.outcome = CASE i = 0 -> 0
                         [] i = 1 -> 4
                         [] i = 2 /\ Route # 1 -> 2
                         [] (i = 5 /\ Route = 3) \/ (i = 4 /\ Route = 4) -> 3
                         [] OTHER -> 1

Report ==
    IF Len(history) = Len(Calls) /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history)) ELSE TRUE
=============================================================================
