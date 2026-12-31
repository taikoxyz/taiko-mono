---------------------- MODULE RecoveryJointTrace ------------------------
EXTENDS Naturals, Sequences, TLC, TraceData

\* G1 has replaced the G0 suffix above the retained checkpoint at 1.
\* Withhold app files at 6 and 7, then supply ELs this far behind at 8.
\* Each run models all four peers. Change just one EL from 4 to 3
\* while keeping the same five app files at 4..8.
VARIABLES maxLag, who, phase, tip, landing, files, held, tags, cursor, waited, rows
vars == <<maxLag, who, phase, tip, landing, files, held, tags, cursor, waited, rows>>
Plans == <<<<0,4,0>>, <<1,0,1>>, <<2,1,maxLag>>, <<4,3,0>>>>
Peers == 1..4
All(x) == [i \in Peers |-> x]
Floor(h) == IF h <= 5 THEN 1 ELSE h - 4
Input == Plans[who]
Key == <<maxLag>> \o Input
Step == Len(rows)
Last(s) == CHOOSE h \in s : \A k \in s : k <= h
Bit(b) == IF b THEN 1 ELSE 0
Mask(s) == Bit(landing \in s) + 2 * Bit(landing+1 \in s) + 4 * Bit(landing+2 \in s)
           + 8 * Bit(landing+3 \in s) + 16 * Bit(landing+4 \in s)

Init ==
    /\ maxLag \in {4,5} /\ who \in Peers
    /\ Exporting \/ Key \in {SubSeq(log[1],1,4) : log \in Logs}
    /\ phase = "land" /\ tip = 5 /\ landing = 1
    /\ files = All(1..5) /\ held = All(1..5) /\ tags = All(<<5,5,1>>)
    /\ cursor = All(0) /\ waited = All(0) /\ rows = <<>>

\* Advancing the L1 checkpoint permits exactly one successor at depth four.
Land ==
    /\ tip < 10 /\ landing' = landing + 1 /\ tip' = tip + 1
    /\ files' = [i \in Peers |-> (files[i] \ {landing}) \cup {tip'}]
    /\ held' = [i \in Peers |-> (held[i] \ {landing}) \cup {tip'}]
    /\ tags' = All(<<tip',tip',landing'>>)
    /\ phase' = "ready" /\ UNCHANGED <<cursor,waited,rows>>

Stop ==
    /\ files' = IF tip = 8 THEN files ELSE
          [i \in Peers |-> files[i] \cap (landing..(tip - Plans[i][tip-5]))]
    /\ phase' = "restart" /\ UNCHANGED <<tip,landing,held,tags,cursor,waited,rows>>
Restart ==
    LET end(i) == IF tip = 8 THEN tip - Plans[i][3] ELSE tip
    IN /\ held' = [i \in Peers |-> held[i] \cap (landing..end(i))]
       /\ tags' = [i \in Peers |-> IF end(i) = tip THEN tags[i]
                                   ELSE <<end(i),end(i),Floor(end(i))>>]
       /\ phase' = "cold" /\ UNCHANGED <<tip,landing,files,cursor,waited,rows>>

\* With no common state the app waits, targeting the newest saved file.
\* The peer supplies that whole prefix. The sync request names neither
\* a new safe hash nor a new finalized hash.
Missing == {i \in Peers : files[i] \cap held[i] = {}}
WaitForPeer ==
    /\ waited' = [i \in Peers |-> IF i \in Missing THEN Last(files[i]) ELSE 0]
    /\ phase' = "sync" /\ UNCHANGED <<tip,landing,files,held,tags,cursor,rows>>
Sync ==
    /\ held' = [i \in Peers |-> IF i \in Missing THEN landing..waited[i] ELSE held[i]]
    /\ tags' = [i \in Peers |-> IF i \in Missing THEN [tags[i] EXCEPT ![1] = waited[i]] ELSE tags[i]]
    /\ phase' = "synced" /\ UNCHANGED <<tip,landing,files,cursor,waited,rows>>

\* Open returns the highest state available on both sides. Comet replays
\* each peer's missing heights in order. A peer already at tip does no
\* replay, so its safe and finalized tags can lag behind its app trust.
Open ==
    /\ cursor' = [i \in Peers |-> Last(files[i] \cap held[i])]
    /\ phase' = "info" /\ UNCHANGED <<tip,landing,files,held,tags,waited,rows>>
ReplayOne(i) ==
    LET h == cursor[i] + 1
    IN /\ h <= tip
       /\ files' = [files EXCEPT ![i] = @ \cup {h}]
       /\ held' = [held EXCEPT ![i] = @ \cup {h}]
       /\ cursor' = [cursor EXCEPT ![i] = h]
       /\ tags' = IF h = tip THEN [tags EXCEPT ![i] = <<tip,tip,landing>>] ELSE tags
       /\ UNCHANGED <<phase,tip,landing,waited,rows>>
\* Tags are sampled at quiet boundaries, not during the individual calls.
Finish ==
    /\ \A i \in Peers : cursor[i] = tip
    /\ cursor' = All(0)
    /\ phase' = "restored" /\ UNCHANGED <<tip,landing,files,held,tags,waited,rows>>

Sample(next) ==
    LET h == Last(files[who])
        live == phase \in {"ready","restored"}
        online == IF live THEN <<tip,landing,tip-1>> ELSE <<0,0,0>>
        row == Key \o <<Step,1,landing,h,Floor(h),Mask(files[who]),Bit(phase = "cold")>>
               \o tags[who] \o <<Mask(held[who]),waited[who],cursor[who]>> \o online
    IN /\ rows' = Append(rows,row)
       /\ Exporting \/ \E log \in Logs :
             Len(rows') <= Len(log) /\ rows' = SubSeq(log,1,Len(rows'))
       /\ waited' = IF phase = "info" THEN All(0) ELSE waited
       /\ phase' = next /\ UNCHANGED <<tip,landing,files,held,tags,cursor>>
Next ==
    /\ phase # "done" /\ UNCHANGED <<maxLag,who>>
    /\ CASE phase = "land" -> Land
         [] phase = "ready" -> Sample(IF tip <= 8 THEN "stop" ELSE IF tip = 9 THEN "land" ELSE "done")
         [] phase = "stop" -> Stop
         [] phase = "restart" -> Restart
         [] phase = "cold" -> Sample("open")
         [] phase = "open" -> IF Missing = {} THEN Open ELSE WaitForPeer
         [] phase = "sync" -> Sync
         [] phase = "synced" -> Open
         [] phase = "info" -> Sample("replay")
         [] phase = "replay" -> (\E i \in Peers : ReplayOne(i)) \/ Finish
         [] phase = "restored" -> Sample("land")

\* Check all peers, even those outside this projection. A peer may have a
\* newer file than the current EL head, or vice versa, but never a hole.
PeerOrder(i) ==
    LET d == Last(files[i])
        e == IF held[i] = {} THEN landing-1 ELSE Last(held[i])
        app == IF tip \in {6,7} THEN tip - Plans[i][tip-5] ELSE tip
        el == IF tip = 8 THEN tip - Plans[i][3] ELSE tip
        pending == phase \in {"cold","open","info","sync","synced"}
        viaPeer == tip = 8 /\ el = 3
        synced == viaPeer /\ phase \in {"synced","info","replay","restored","land"}
    IN /\ d \in app..tip /\ files[i] = landing..d
       /\ e \in el..tip /\ held[i] = landing..e
       /\ waited[i] = IF viaPeer /\ phase \in {"sync","synced","info"} THEN 8 ELSE 0
       /\ IF phase = "replay" THEN cursor[i] = (IF d < e THEN d ELSE e)
          ELSE /\ d = IF pending \/ phase = "restart" THEN app ELSE tip
               /\ e = IF pending /\ ~synced THEN el ELSE tip
               /\ cursor[i] = IF phase = "info" THEN (IF d < e THEN d ELSE e) ELSE 0
               /\ tags[i] = IF synced THEN <<8,3,1>> ELSE <<e,e,IF e < 6 THEN 1 ELSE e-4>>

\* Check the last observation from its position, independent of phase.
Observation(k) ==
    LET h == CASE k < 4 -> 6 [] k < 8 -> 7 [] k < 12 -> 8 [] OTHER -> k-3
        d == IF k \in {1,2,5,6} THEN h - Input[h-5] ELSE h
        viaPeer == k \in {10,11} /\ Input[3] = 5
        e == IF k \in {9,10} /\ ~viaPeer THEN 8 - Input[3] ELSE h
        safe == IF viaPeer THEN 3 ELSE e
        target == IF k = 10 /\ viaPeer THEN 8 ELSE 0
        reply == IF k \in {2,6,10} THEN (IF d < e THEN d ELSE e) ELSE 0
        live == IF k \in {1,2,5,6,9,10} THEN <<0,0,0>> ELSE <<h,h-4,h-1>>
    IN Key \o <<k,1,h-4,d,IF d < 6 THEN 1 ELSE d-4,2^(d+5-h)-1,
                 Bit(k \in {1,5,9}),e,safe,IF safe < 6 THEN 1 ELSE safe-4,
                 2^(e+5-h)-1,target,reply>> \o live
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
