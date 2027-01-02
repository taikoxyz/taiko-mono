--------------------- MODULE RecoveryConfirmTrace ---------------------
EXTENDS RosterPower, TLC, TraceData

\* Continue a stable branch of RecoveryFreshTrace at NewHeight.
\* The saved votes and the next proposer's live LastCommit can differ.
\* Flags follow BlockIDFlag. Zero means the field has no observation yet.
VARIABLES old, route, after, arrival, s, rows
vars == <<old,route,after,arrival,s,rows>>
Input == <<old,route,after,arrival>>
Absent == 1
Commit == 2
Nil == 3
Members == {"A","B","C"}
Bit(p) == IF p THEN 1 ELSE 0
Mask(keys) == Bit("A" \in keys) + 2 * Bit("B" \in keys) + 4 * Bit("C" \in keys)
Init ==
    /\ old \in 0..1 /\ route \in {0,4,5,7,8} /\ after \in {2,10} /\ arrival \in 0..2
    /\ Exporting \/ Input \in {SubSeq(log[1],1,4) : log \in Logs}
    /\ rows = <<>>
    /\ s = [signed |-> 0, seen |-> [v \in Members |-> 0],
            delivered |-> FALSE, memory |-> 0, prepare |-> 0, embedded |-> 0,
            processed |-> {}, process |-> 0, votes |-> {}, commits |-> {},
            applied |-> {}, decided |-> 0, confirmed |-> 0, seen7 |-> {},
            reopened |-> {}, miss |-> 0, anchor |-> 0]

Parent ==
    LET signed == IF route = 0 THEN Commit ELSE Nil
        seen == [v \in Members |-> IF v = "A" /\ route # 5 THEN signed ELSE Absent]
    IN s' = [s EXCEPT !.signed = signed, !.seen = seen, !.memory = seen["C"],
                      !.anchor = IF after = 2 THEN 69 ELSE 68]

\* Only NewHeight still accepts the previous height's precommit.
Receive(slot) ==
    IF arrival = slot
    THEN s' = [s EXCEPT !.delivered = TRUE, !.memory = IF s.prepare = 0 THEN s.signed ELSE @]
    ELSE UNCHANGED s

\* A holds seat zero in the parent. Both nil and absent leave its bit set.
Propose ==
    /\ s.prepare # 0
    /\ s' = [s EXCEPT !.embedded = s.prepare, !.process = s.prepare,
                      !.processed = {"C"}, !.votes = {"C"}, !.miss = Bit(s.prepare # Commit)]
Relay ==
    /\ s.process = s.embedded
    /\ s' = [s EXCEPT !.processed = Members, !.votes = Members]
Precommit ==
    /\ BlockQuorum(1,1,2,s.votes)
    /\ s' = [s EXCEPT !.commits = s.processed]
Save ==
    /\ BlockQuorum(1,1,2,s.commits)
    /\ s' = [s EXCEPT !.applied = Members, !.decided = s.embedded,
                      !.confirmed = s.embedded, !.memory = 0, !.seen7 = Members]
Reopen ==
    /\ s.applied = Members
    /\ s' = [s EXCEPT !.reopened = s.applied]
Observation ==
    <<s.signed,s.seen["A"],s.seen["B"],s.seen["C"],Bit(s.delivered),s.memory,
      s.prepare,s.embedded,Mask(s.processed),s.process,Mask(s.votes),Mask(s.commits),
      Mask(s.applied),s.decided,s.confirmed,Mask(s.seen7),Mask(s.reopened),s.miss,s.anchor>>
Next ==
    /\ Len(rows) < 9 /\ UNCHANGED <<old,route,after,arrival>>
    /\ LET n == Len(rows)+1
       IN /\ CASE n = 1 -> Parent
               [] n = 2 -> Receive(1)
               [] n = 3 -> s' = [s EXCEPT !.prepare = s.memory]
               [] n = 4 -> Receive(2)
               [] n = 5 -> Propose
               [] n = 6 -> Relay
               [] n = 7 -> Precommit
               [] n = 8 -> Save
               [] n = 9 -> Reopen
          /\ rows' = Append(rows,Input \o <<n>> \o Observation')
    /\ Exporting \/ \E log \in Logs :
          Len(rows') <= Len(log) /\ rows' = SubSeq(log,1,Len(rows'))

ConfirmOrder ==
    LET n == Len(rows)
        a == IF route = 0 THEN 2 ELSE 3
        flag == IF arrival = 1 THEN a ELSE 1
        seenA == CASE route = 0 -> 2 [] route \in {4,7,8} -> 3 [] OTHER -> 1
        at(k,v) == IF n >= k THEN v ELSE 0
        processed == CASE n < 5 -> {} [] n = 5 -> {"C"} [] OTHER -> Members
        done == IF n >= 8 THEN Members ELSE {}
    IN /\ s.signed = at(1,a)
       /\ s.seen = [v \in Members |-> at(1,IF v = "A" THEN seenA ELSE 1)]
       /\ s.delivered = ((arrival = 1 /\ n >= 2) \/ (arrival = 2 /\ n >= 4))
       /\ s.memory = CASE n = 1 -> 1 [] n \in 2..7 -> flag [] OTHER -> 0
       /\ s.prepare = at(3,flag) /\ s.embedded = at(5,flag) /\ s.process = at(5,flag)
       /\ s.processed = processed /\ s.votes = processed
       /\ s.commits = IF n >= 7 THEN Members ELSE {}
       /\ s.applied = done /\ s.decided = at(8,flag) /\ s.confirmed = at(8,flag)
       /\ s.seen7 = done /\ s.reopened = IF n = 9 THEN Members ELSE {}
       /\ s.miss = at(5,IF route = 0 /\ arrival = 1 THEN 0 ELSE 1)
       /\ s.anchor = at(1,IF after = 10 THEN 68 ELSE 69)
       /\ n > 0 => rows[n] = Input \o <<n>> \o Observation

ConfirmSpec == Init /\ [][Next]_vars /\ WF_vars(Next)
ConfirmProgress ==
    /\ [][/\ Len(rows) > 0 => s'.seen = s.seen
          /\ s.prepare # 0 => s'.prepare = s.prepare]_vars
    /\ ((Exporting /\ rows = <<>>) ~> (Len(rows) = 9 /\ s.reopened = Members))
ConfirmReport ==
    IF Len(rows) = 9 /\ (Exporting \/ rows \in Logs)
    THEN PrintT("ETNA " \o ToString(rows)) ELSE TRUE
==========================================================================
