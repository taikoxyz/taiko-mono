------------------------- MODULE CollectionTrace -------------------------
EXTENDS Naturals, Sequences, TLC, TraceData

\* Small-batch scheduling in one running lander. The checkpoint starts at
\* height 1 with two more decided blocks. One observation per status call.
VARIABLES mode, period, now, delay, waiting, settled, history
vars == <<mode,period,now,delay,waiting,settled,history>>
Min(a,b) == IF a < b THEN a ELSE b
Bit(b) == IF b THEN 1 ELSE 0
Empty == [id |-> <<>>, started |-> 0]

Init ==
    /\ mode \in 0..8 /\ period \in {10,20}
    /\ now = 0 /\ delay = period /\ waiting = Empty
    /\ settled = 0 /\ history = <<>>

\* Mode 7 stays down for two polls. Mode 8 recovers after the first
\* error, then has a separate outage between 2*period+1 and 3*period+1.
Changed == now >= 5
Second == Changed /\ now <= period
Outage == (Second /\ mode \in {2,3,5,6,7,8})
          \/ (mode = 7 /\ Changed /\ now <= 2*period)
          \/ (mode = 8 /\ now > 2*period /\ now <= 3*period)
Height == IF settled # 0 THEN settled ELSE IF mode = 3 /\ Changed THEN 2 ELSE 1
Generation == Bit(mode = 5 /\ Changed)
HashChanged == Bit(Height # 1 \/ (mode = 6 /\ Second))
Id == <<Generation,Height,HashChanged>>
Tip == CASE Outage -> 0
         [] mode = 0 /\ Changed -> 4
         [] mode = 1 /\ Changed -> 5
         [] mode = 4 /\ Second -> 1
         [] OTHER -> 3
Reference == CASE settled # 0 -> 30
               [] ~Changed -> 20
               [] mode < 2 \/ Second -> 21
               [] OTHER -> 22
Done == settled # 0 /\ history[Len(history)][7] = settled /\ history[Len(history)][9] = 1

\* Reconcile the L1 snapshot even if the following status call fails.
\* A successful poll can wake early for collection. A failed poll takes
\* the retry delay even when that passes the collection deadline.
Poll ==
    /\ ~Done /\ UNCHANGED <<mode,period>>
    /\ LET prior == IF waiting.id = Id THEN waiting ELSE Empty
           count == IF Tip > Height THEN Tip - Height ELSE 0
           started == IF prior = Empty THEN now ELSE prior.started
           due == count >= 4 \/ (count > 0 /\ now >= started+25)
           size == IF due THEN count ELSE 0
       IN /\ waiting' = CASE Outage -> prior
                          [] count = 0 \/ due -> Empty
                          [] OTHER -> [id |-> Id, started |-> started]
          /\ now' = now + (CASE Outage -> delay
                             [] waiting' = Empty -> period
                             [] OTHER -> Min(period,started+25-now))
          /\ delay' = IF Outage THEN Min(2*delay,30) ELSE period
          /\ settled' = IF due THEN Tip ELSE settled
          /\ history' = Append(history,
              <<mode,period,Len(history)+1,now,Reference,Generation,Height,
                HashChanged,Bit(~Outage),Tip,size,Bit(due),size,Bit(due),Height+size>>)
    /\ Exporting \/ \E log \in Logs :
         Len(history') <= Len(log) /\ history' = SubSeq(log,1,Len(history'))

\* Independent timetable. In the four reset cases the first new
\* backlog observation comes at 2*period. A double outage hits the cap
\* only with a twenty-second period.
Times ==
    CASE mode = 1 -> <<0,period,2*period>>
      [] mode = 8 -> IF period = 10 THEN <<0,10,20,25,35,45>> ELSE <<0,20,40,60,80>>
      [] mode = 7 -> IF period = 10 THEN <<0,10,20,40,50>> ELSE <<0,20,40,70,90>>
      [] mode \in {3,4,5,6} -> IF period = 10 THEN <<0,10,20,30,40,45,55>> ELSE <<0,20,40,60,65,85>>
      [] period = 10 -> <<0,10,20,25,35>>
      [] mode = 2 -> <<0,20,40,60>>
      [] OTHER -> <<0,20,25,45>>
Target == CASE mode = 0 -> 4 [] mode = 1 -> 5 [] OTHER -> 3
LandingPoll == IF mode = 8 /\ period = 20 THEN 3 ELSE Len(Times)-1
CollectionOrder ==
    /\ Len(history) <= Len(Times)
    /\ \A i \in DOMAIN history :
         LET landing == i = LandingPoll
             size == IF landing THEN Target-(IF mode = 3 THEN 2 ELSE 1) ELSE 0
         IN /\ history[i][4] = Times[i]
            /\ mode = 8 => history[i][9] = Bit(i \notin {2,4})
            /\ SubSeq(history[i],11,14) = <<size,Bit(landing),size,Bit(landing)>>
            /\ history[i][15] = (IF i >= LandingPoll THEN Target
                                 ELSE IF mode = 3 /\ i > 1 THEN 2 ELSE 1)
    /\ Done => Len(history) = Len(Times) /\ waiting = Empty

Spec == Init /\ [][Poll]_vars /\ WF_vars(Poll)
CollectionProgress == (Exporting /\ Len(history) = 1) ~> Done
Report ==
    IF Done /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history)) ELSE TRUE
============================================================================
