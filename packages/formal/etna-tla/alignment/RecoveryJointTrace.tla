---------------------- MODULE RecoveryJointTrace ------------------------
EXTENDS Naturals, Sequences, TLC, TraceData

\* G1 has replaced the G0 suffix above the retained checkpoint at 1.
\* Withhold app files at 6 and 7, then supply ELs this far behind at 8.
\* All four validators run together. Only the exported view varies.
Plans == <<<<0,4,0>>, <<1,0,1>>, <<2,1,4>>, <<4,3,0>>>>
Peers == DOMAIN Plans
All(x) == [i \in Peers |-> x]
Floor(h) == IF h <= 5 THEN 1 ELSE h - 4
VARIABLES who, phase, tip, landing, files, held, tags, cursor, rows
vars == <<who, phase, tip, landing, files, held, tags, cursor, rows>>
Input == Plans[who]
Step == Len(rows)
Last(s) == CHOOSE h \in s : \A k \in s : k <= h
Bit(b) == IF b THEN 1 ELSE 0
Mask(s) == Bit(landing \in s) + 2 * Bit(landing+1 \in s) + 4 * Bit(landing+2 \in s)
           + 8 * Bit(landing+3 \in s) + 16 * Bit(landing+4 \in s)

Init ==
    /\ who \in Peers
    /\ Exporting \/ Input \in {SubSeq(log[1],1,3) : log \in Logs}
    /\ phase = "land" /\ tip = 5 /\ landing = 1
    /\ files = All(1..5) /\ held = All(1..5) /\ tags = All(<<5,5,1>>)
    /\ cursor = All(0) /\ rows = <<>>

\* Advancing the L1 checkpoint permits exactly one successor at depth four.
Land ==
    /\ tip < 10 /\ landing' = landing + 1 /\ tip' = tip + 1
    /\ files' = [i \in Peers |-> (files[i] \ {landing}) \cup {tip'}]
    /\ held' = [i \in Peers |-> (held[i] \ {landing}) \cup {tip'}]
    /\ tags' = All(<<tip',tip',landing'>>)
    /\ phase' = "ready" /\ UNCHANGED <<cursor,rows>>

Stop ==
    /\ files' = IF tip = 8 THEN files ELSE
          [i \in Peers |-> files[i] \cap (landing..(tip - Plans[i][tip-5]))]
    /\ phase' = "restart" /\ UNCHANGED <<tip,landing,held,tags,cursor,rows>>
Restart ==
    LET end(i) == IF tip = 8 THEN tip - Plans[i][3] ELSE tip
    IN /\ held' = [i \in Peers |-> held[i] \cap (landing..end(i))]
       /\ tags' = [i \in Peers |-> IF end(i) = tip THEN tags[i]
                                   ELSE <<end(i),end(i),Floor(end(i))>>]
       /\ phase' = "cold" /\ UNCHANGED <<tip,landing,files,cursor,rows>>

\* Open returns the highest state available on both sides. Each Comet
\* handshake can replay the missing heights in order, independently.
Open ==
    /\ cursor' = [i \in Peers |-> Last(files[i] \cap held[i])]
    /\ phase' = "info" /\ UNCHANGED <<tip,landing,files,held,tags,rows>>
ReplayOne(i) ==
    LET h == cursor[i] + 1
    IN /\ h <= tip
       /\ files' = [files EXCEPT ![i] = @ \cup {h}]
       /\ held' = [held EXCEPT ![i] = @ \cup {h}]
       /\ cursor' = [cursor EXCEPT ![i] = h]
       /\ UNCHANGED <<phase,tip,landing,tags,rows>>
\* Tags are sampled at quiet boundaries, not during the individual calls.
Finish ==
    /\ \A i \in Peers : cursor[i] = tip
    /\ tags' = All(<<tip,tip,landing>>) /\ cursor' = All(0)
    /\ phase' = "restored" /\ UNCHANGED <<tip,landing,files,held,rows>>

Sample(next) ==
    LET h == Last(files[who])
        live == phase \in {"ready","restored"}
        online == IF live THEN <<tip,landing,tip-1>> ELSE <<0,0,0>>
        row == Input \o <<Step,1,landing,h,Floor(h),Mask(files[who]),Bit(phase = "cold")>>
               \o tags[who] \o <<Mask(held[who]),cursor[who]>> \o online
    IN /\ rows' = Append(rows,row)
       /\ Exporting \/ \E log \in Logs :
             Len(rows') <= Len(log) /\ rows' = SubSeq(log,1,Len(rows'))
       /\ phase' = next /\ UNCHANGED <<tip,landing,files,held,tags,cursor>>
Next ==
    /\ phase # "done" /\ UNCHANGED who
    /\ CASE phase = "land" -> Land
         [] phase = "ready" -> Sample(IF tip <= 8 THEN "stop" ELSE IF tip = 9 THEN "land" ELSE "done")
         [] phase = "stop" -> Stop
         [] phase = "restart" -> Restart
         [] phase = "cold" -> Sample("open")
         [] phase = "open" -> Open
         [] phase = "info" -> Sample("replay")
         [] phase = "replay" -> (\E i \in Peers : ReplayOne(i)) \/ Finish
         [] phase = "restored" -> Sample("land")

\* Check all peers, even those outside this projection. A peer may have a
\* newer file than the current EL head, or vice versa, but never a hole.
PeerOrder(i) ==
    LET d == Last(files[i])
        e == Last(held[i])
        app == IF tip \in {6,7} THEN tip - Plans[i][tip-5] ELSE tip
        el == IF tip = 8 THEN tip - Plans[i][3] ELSE tip
        cold == phase \in {"cold","open","info"}
    IN /\ d \in app..tip /\ files[i] = landing..d
       /\ e \in el..tip /\ held[i] = landing..e
       /\ IF phase = "replay" THEN cursor[i] = (IF d < e THEN d ELSE e)
          ELSE /\ d = IF cold \/ phase = "restart" THEN app ELSE tip
               /\ e = IF cold THEN el ELSE tip
               /\ cursor[i] = IF phase = "info" THEN tip - Plans[i][tip-5] ELSE 0
               /\ tags[i] = <<e,e,IF e < 6 THEN 1 ELSE e-4>>

\* Check the last observation from its position, independent of phase.
Observation(k) ==
    LET h == CASE k < 4 -> 6 [] k < 8 -> 7 [] k < 12 -> 8 [] OTHER -> k-3
        d == IF k \in {1,2,5,6} THEN h - Input[h-5] ELSE h
        e == IF k \in {9,10} THEN 8 - Input[3] ELSE h
        reply == IF k \in {2,6,10} THEN h - Input[h-5] ELSE 0
        live == IF k \in {1,2,5,6,9,10} THEN <<0,0,0>> ELSE <<h,h-4,h-1>>
    IN Input \o <<k,1,h-4,d,IF d < 6 THEN 1 ELSE d-4,2^(d+5-h)-1,
                   Bit(k \in {1,5,9}),e,e,IF e < 6 THEN 1 ELSE e-4,2^(e+5-h)-1,reply>> \o live
JointOrder ==
    /\ tip = landing + 4 /\ landing \in 1..6
    /\ \A i \in Peers : PeerOrder(i)
    /\ Step > 0 => rows[Step] = Observation(Step-1)
JointSpec == Init /\ [][Next]_vars /\ WF_vars(Next)
JointProgress ==
    /\ [][tip' >= tip /\ landing' >= landing]_vars
    /\ ((Exporting /\ rows = <<>>) ~> (phase = "done" /\ Step = 14 /\ tip = 10))
JointReport ==
    IF phase = "done" /\ (Exporting \/ rows \in Logs)
    THEN PrintT("ETNA " \o ToString(rows)) ELSE TRUE
==========================================================================
