---------------------- MODULE RecoveryWeightTrace ----------------------
EXTENDS Naturals, Sequences, TLC, TraceData

\* H3 survives recovery. The H4 full store gives the committee at H6.
\* The fixture checks H4 and H5 fallback signatures, the raw H4 records
\* and the powers at H6 before starting this window at H8.
VARIABLES heavy, replace, chain, phase, released, view, decisions, stored, app, rows
Inputs == <<heavy,replace>>
vars == <<Inputs,chain,phase,released,view,decisions,stored,app,rows>>
L1 == INSTANCE RecoveryReturnTrace WITH
    readAt <- 0, app <- 8, target <- 8, trusted <- 8, online <- {}, starts <- <<>>,
    votes <- <<>>, rows <- <<>>
A == 1
B == 2
Peers == 1..4
All(x) == [i \in Peers |-> x]
Power == <<1,1,2,heavy>>
Sum(s) == LET w(i) == IF i \in s THEN Power[i] ELSE 0
          IN w(1) + w(2) + w(3) + w(4)
Quorum(v) == 3 * Sum(v) > 2 * Sum(Peers)
Checkpoint == L1!Checkpoint - 3
Tip == 8 + Len(decisions)
Goal(i) == IF (i = A /\ Checkpoint = 5) \/ (i = B /\ ~released) THEN 4 ELSE Checkpoint
Ready == {i \in Peers : view[i] + 4 > Tip /\ app[i] = Tip}
Step == Len(rows)

Init ==
    /\ heavy \in {2,3} /\ replace \in {0,1}
    /\ Exporting \/ Inputs \in {SubSeq(s[1],1,2) : s \in Logs}
    /\ chain = <<"base","config9">> /\ phase = "follow" /\ released = FALSE
    /\ view = All(4) /\ decisions = <<>> /\ stored = All(8) /\ app = All(8) /\ rows = <<>>

\* Polling, deciding, writing a block and applying it can interleave.
\* A stored decision need not be executable at that peer's local pin.
Poll(i) ==
    /\ view[i] < Goal(i) /\ view' = [view EXCEPT ![i] = Goal(i)]
    /\ UNCHANGED <<chain,phase,released,decisions,stored,app,rows>>
Decide ==
    /\ Quorum(Ready) /\ decisions' = Append(decisions,Ready)
    /\ UNCHANGED <<chain,phase,released,view,stored,app,rows>>
Store(i) ==
    /\ stored[i] < Tip /\ app[i] = stored[i] /\ stored' = [stored EXCEPT ![i] = @+1]
    /\ UNCHANGED <<chain,phase,released,view,decisions,app,rows>>
Apply(i) ==
    /\ app[i] < stored[i] /\ app[i] < view[i]+4 /\ app' = [app EXCEPT ![i] = @+1]
    /\ UNCHANGED <<chain,phase,released,view,decisions,stored,rows>>

\* Separate samples immediately before and after releasing B to 5.
\* Let both peers reach 6 only once the surviving landing becomes final.
Observe ==
    /\ ~Quorum(Ready)
    /\ \A i \in Peers : view[i] = Goal(i) /\ stored[i] = Tip
           /\ (app[i] = stored[i] \/ app[i] = view[i]+4)
    /\ LET yes == IF Tip > 8 THEN L1!Mask(decisions[1]) ELSE 0
           r == Inputs \o <<Step,L1!Latest,L1!Final,L1!First,L1!Receipt,L1!Pending-3,Checkpoint,
                             view[A],view[B],Tip,app[A],app[B],stored[A],stored[B],
                             Power[3],Power[4],Sum(Peers),yes>>
       IN rows' = Append(rows,r)
    /\ phase' = CASE Checkpoint = 6 -> "done"
                  [] L1!Latest = 3 /\ replace = 1 /\ L1!First = 1 -> "replace"
                  [] L1!Latest = 4+replace /\ ~released -> "release"
                  [] OTHER -> "mine"
    /\ UNCHANGED <<chain,released,view,decisions,stored,app>>
Next ==
    /\ UNCHANGED Inputs
    /\ CASE phase = "follow" ->
               Decide \/ Observe \/ (\E i \in Peers : Poll(i) \/ Store(i) \/ Apply(i))
         [] phase = "release" -> /\ released' = TRUE /\ phase' = "follow"
                                 /\ UNCHANGED <<chain,view,decisions,stored,app,rows>>
         [] phase \in {"mine","replace"} ->
               /\ IF phase = "mine" THEN L1!Mine ELSE L1!Replace
               /\ UNCHANGED <<released,view,decisions,stored,app,rows>>
         [] OTHER -> FALSE
    /\ Exporting \/ rows' = rows \/ \E log \in Logs :
         Len(rows') <= Len(log) /\ rows' = SubSeq(log,1,Len(rows'))

\* Schedule-only reference. At 4/6 C and D must wait for B, at 5/7
\* they finish H9 before the replacement choice. A keeps its pin until 6 is final.
Expected(k) ==
    LET release == 3 + 2*replace
        last == k = release+1
        h == CASE k < 2 -> k+2 [] k < release -> k+2-replace [] OTHER -> k+1-replace
        x == IF k = 0 THEN 0 ELSE IF k = 1 THEN 1 ELSE 1+replace
        tx == CASE k = 0 \/ (replace = 1 /\ k = 2) -> 0 [] k = 1 -> 3 [] OTHER -> 3+replace
        tip == IF last THEN 10 ELSE IF heavy = 2 /\ k < release THEN 8 ELSE 9
        yes == IF tip = 8 THEN 0 ELSE IF heavy = 2 THEN 14 ELSE 12
        a == IF last THEN 6 ELSE 4
        b == IF last THEN 6 ELSE IF k >= release THEN 5 ELSE 4
    IN Inputs \o <<k,h,h-2,x,tx,IF tx = 0 THEN 5 ELSE 6,IF last THEN 6 ELSE 5,
                   a,b,tip,a+4,b+4,tip,tip,2,heavy,4+heavy,yes>>
WeightOrder ==
    /\ Checkpoint = IF L1!Final >= 3+replace THEN 6 ELSE 5
    /\ released => L1!Latest >= 4+replace
    /\ view[A] > 4 => Checkpoint = 6
    /\ view[B] > 4 => released
    /\ Tip > 8 => IF heavy = 2 THEN released /\ decisions[1] = {B,3,4}
                   ELSE decisions[1] = {3,4}
    /\ Tip <= Checkpoint+4
    /\ \A i \in Peers : app[i] <= view[i]+4 /\ app[i] <= stored[i] /\ stored[i] <= Tip
    /\ Step > 0 => rows[Step] = Expected(Step-1)
WeightSpec == Init /\ [][Next]_vars /\ WF_vars(Next)
WeightProgress ==
    /\ [][L1!Final' >= L1!Final /\ SubSeq(chain',1,L1!Final) = SubSeq(chain,1,L1!Final)
           /\ Tip' >= Tip /\ \A i \in Peers : app'[i] >= app[i] /\ view'[i] >= view[i]]_vars
    /\ ((Exporting /\ Step = 0) ~> (phase = "done" /\ Step = 5+2*replace /\ app = All(10)))
WeightReport ==
    IF phase = "done" /\ (Exporting \/ rows \in Logs)
    THEN PrintT("ETNA " \o ToString(rows)) ELSE TRUE
=============================================================================
