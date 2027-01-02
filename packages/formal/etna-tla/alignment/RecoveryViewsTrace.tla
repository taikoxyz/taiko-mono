---------------------- MODULE RecoveryViewsTrace ----------------------
EXTENDS Naturals, Sequences, FiniteSets, TLC, TraceData

\* G1 with four equal-power validators. The checkpoint advances by one
\* per landing. Independent finalized reads are prefixes of the same L1.
VARIABLES laggers, staged, interrupt, phase, checkpoint, cap, view, online, stalled,
          decisions, votes, stored, tags, app, anchor, rows, wal, info, replaying
resume == <<wal,info,replaying>>
vars == <<laggers,staged,interrupt,resume,phase,checkpoint,cap,view,online,stalled,
          decisions,votes,stored,tags,app,anchor,rows>>
A == 1
B == 2
Peers == 1..4
All(x) == [i \in Peers |-> x]
Bit(b) == IF b THEN 1 ELSE 0
Mask(s) == Bit(A \in s) + 2 * Bit(B \in s) + 4 * Bit(3 \in s) + 8 * Bit(4 \in s)
Input == <<laggers,staged,interrupt>>
Step == Len(rows)
Tip == 8 + Len(decisions)
Goal(i) == IF cap[i] < checkpoint THEN cap[i] ELSE checkpoint
Enough(s) == 3 * Cardinality(s) > 2 * Cardinality(Peers)

\* Only the outside actions are scheduled. The two recoveries expose A
\* directly to 6 or first to 5. The last two landings proceed without B.
Moves == <<"land">> \o (IF laggers = 2 THEN <<"freeB">> ELSE <<>>)
         \o <<"land">> \o (IF interrupt = 1 THEN <<"stop","launch">> ELSE <<>>)
         \o (IF staged = 1 THEN <<"partial">> ELSE <<>>)
         \o <<"freeA","swap","land">>
Init ==
    /\ laggers \in 1..2 /\ staged \in 0..1 /\ interrupt \in 0..1
    /\ Exporting \/ Input \in {SubSeq(log[1],1,3) : log \in Logs}
    /\ phase = "sample" /\ checkpoint = 4 /\ view = All(4)
    /\ cap = [i \in Peers |-> IF i <= laggers THEN 4 ELSE 8]
    /\ online = Peers /\ stalled = FALSE /\ decisions = <<>> /\ votes = <<>>
    /\ stored = All(8) /\ tags = All(<<8,8,4>>) /\ app = All(8) /\ anchor = All(4)
    /\ rows = <<>> /\ wal = 8 /\ info = 0 /\ replaying = FALSE
Move ==
    LET m == Moves[Step]
    IN /\ checkpoint' = checkpoint + Bit(m \in {"land","swap"})
       /\ online' = CASE m = "swap" -> online \ {B}
                      [] m = "stop" -> online \ {A}
                      [] OTHER -> online
       /\ cap' = CASE m = "freeB" -> [cap EXCEPT ![B] = 8]
                   [] m = "partial" -> [cap EXCEPT ![A] = 5]
                   [] m = "freeA" -> [cap EXCEPT ![A] = 8]
                   [] OTHER -> cap
       /\ phase' = CASE m = "stop" -> "open" [] m = "launch" -> "launch" [] OTHER -> "run"
       /\ stalled' = FALSE
       /\ UNCHANGED <<view,decisions,votes,stored,tags,app,anchor,rows,resume>>

\* Reopen just the ABCI app, leaving Comet offline. The handshake then
\* retries the saved decision, with the same L1 limit as before shutdown.
Open ==
    /\ A \notin online /\ wal = stored[A] /\ tags[A][1] = app[A]
    /\ info' = app[A] /\ phase' = "sample"
    /\ UNCHANGED <<checkpoint,cap,view,online,stalled,decisions,votes,stored,tags,app,anchor,rows,wal,replaying>>
Launch ==
    /\ A \notin online /\ info = app[A] /\ stored[A] = info + 1 /\ wal = stored[A]
    /\ online' = online \cup {A} /\ replaying' = TRUE /\ info' = 0 /\ phase' = "run"
    /\ UNCHANGED <<checkpoint,cap,view,stalled,decisions,votes,stored,tags,app,anchor,rows,wal>>
Read(i) ==
    /\ view[i] < Goal(i) /\ view' = [view EXCEPT ![i] = Goal(i)]
    /\ UNCHANGED <<phase,stalled,decisions,votes,stored,tags,app,anchor,rows>>

\* A quorum must approve a full proposal. At 9 even a lagging peer can
\* precommit after seeing the quorum, so omit that signer set. Thereafter
\* only three peers can participate, and all three signatures are needed.
active == {i \in online : app[i] = Tip /\ ~(i = A /\ replaying)}
approvers == {i \in active : view[i] >= checkpoint}
Decide ==
    /\ Tip < checkpoint + 4 /\ Enough(approvers)
    /\ decisions' = Append(decisions,[anchor |-> checkpoint, yes |-> approvers])
    /\ votes' = IF Tip = 8 THEN votes ELSE Append(votes,active)
    /\ UNCHANGED <<phase,stalled,view,stored,tags,app,anchor,rows>>

\* Save the decided block before FinalizeBlock. A blocked call holds up
\* only this peer. Forkchoice uses the decided anchor even on a later pin.
Save(i) ==
    /\ stored[i] < Tip /\ stored[i] = app[i]
    /\ stored' = [stored EXCEPT ![i] = @ + 1]
    /\ UNCHANGED <<phase,stalled,view,decisions,votes,tags,app,anchor,rows>>
Record ==
    /\ wal < stored[A] /\ wal' = stored[A]
    /\ UNCHANGED <<phase,stalled,view,decisions,votes,stored,tags,app,anchor,rows,info,replaying>>
Execute(i) ==
    LET h == stored[i]
    IN /\ tags[i][1] < h /\ (i = A => wal = h)
       /\ LET c == decisions[h-8].anchor
          IN /\ c <= view[i] /\ tags' = [tags EXCEPT ![i] = <<h,h,c>>]
       /\ UNCHANGED <<phase,stalled,view,decisions,votes,stored,app,anchor,rows>>
Commit(i) ==
    /\ app[i] < tags[i][1]
    /\ app' = [app EXCEPT ![i] = stored[i]]
    /\ anchor' = [anchor EXCEPT ![i] = tags[i][3]]
    /\ replaying' = (replaying /\ i # A)
    /\ UNCHANGED <<phase,stalled,view,decisions,votes,stored,tags,rows,wal,info>>

\* Sample only after delivery and local execution have drained or reached
\* a missing finalized anchor. A positive new round witnesses the stall.
Drained ==
    /\ wal = stored[A]
    /\ \A i \in online :
          /\ view[i] = Goal(i) /\ tags[i][1] = app[i]
          /\ stored[i] = Tip \/ stored[i] > app[i]
          /\ stored[i] > app[i] => stored[i] > view[i] + 4
Stall ==
    /\ Drained /\ Tip < checkpoint + 4 /\ ~Enough(approvers) /\ ~stalled
    /\ stalled' = TRUE
    /\ UNCHANGED <<phase,view,decisions,votes,stored,tags,app,anchor,rows>>
Quiet ==
    /\ Drained /\ (Tip = checkpoint + 4 \/ stalled) /\ phase' = "sample"
    /\ UNCHANGED <<stalled,view,decisions,votes,stored,tags,app,anchor,rows>>
Capture ==
    LET previous == IF Len(votes) < 2 THEN <<0,0>> ELSE <<Tip-1,Mask(votes[Len(votes)-1])>>
        b == IF B \in online THEN view[B] ELSE 0
        state == IF A \notin online THEN 1 ELSE IF replaying THEN 2 ELSE 0
        disk == IF state = 0 THEN stored[A] ELSE wal
        row == Input \o <<Step,state,checkpoint,view[A],b,Tip,disk,app[A],anchor[A]>>
               \o tags[A] \o <<app[B],Bit(stalled)>> \o previous \o <<info>>
    IN /\ rows' = Append(rows,row)
       /\ phase' = IF Step = Len(Moves) THEN "done" ELSE "move"
       /\ UNCHANGED <<checkpoint,cap,view,online,stalled,decisions,votes,stored,tags,app,anchor,resume>>
Sample ==
    /\ Capture
    /\ Exporting \/ \E log \in Logs :
          Len(rows') <= Len(log) /\ rows' = SubSeq(log,1,Len(rows'))
Next ==
    /\ phase # "done" /\ UNCHANGED Input
    /\ CASE phase = "move" -> Move
         [] phase = "sample" -> Sample
         [] phase = "open" -> Open
         [] phase = "launch" -> Launch
         [] phase = "run" ->
               /\ UNCHANGED <<checkpoint,cap,online,rows>>
               /\ \/ Record
                  \/ \E i \in online : Commit(i)
                  \/ /\ UNCHANGED resume
                     /\ (Decide \/ Stall \/ Quiet \/
                          \E i \in online : Read(i) \/ Save(i) \/ Execute(i))

\* Independent reference from the three inputs and the boundary number.
Observation(k) ==
    LET j == IF k = 0 THEN 0 ELSE k+1-laggers
        state == IF interrupt = 1 /\ j \in 3..4 THEN j-2 ELSE 0
        n == IF state > 0 THEN 2 ELSE IF j > 4 THEN j-2*interrupt ELSE j
        stop == k = 1 /\ laggers = 2
        c == CASE k = 0 -> 4 [] n < 2 -> 5 [] n <= 3+staged -> 6 [] OTHER -> n+3-staged
        a == CASE n < 3 -> 4 [] n = 3 /\ staged = 1 -> 5 [] OTHER -> c
        b == IF c >= 7 THEN 0 ELSE IF stop THEN 4 ELSE c
        t == IF stop THEN 8 ELSE c+4
        h == a+4
        disk == IF h < t THEN h+1 ELSE h
        signed == CASE t = 11 -> <<10,14>> [] t = 12 -> <<11,13>> [] OTHER -> <<0,0>>
    IN Input \o <<k,state,c,a,b,t,disk,h,a,h,h,a,IF t > 10 THEN 10 ELSE t,Bit(stop)>>
       \o signed \o <<IF state = 1 THEN 8 ELSE 0>>

PeerOrder(i) ==
    /\ view[i] \in 4..Goal(i) /\ app[i] <= stored[i] /\ stored[i] <= Tip
    /\ stored[i] <= app[i]+1 /\ anchor[i] = app[i]-4
    /\ tags[i][1] \in app[i]..stored[i] /\ tags[i][2] = tags[i][1]
    /\ tags[i][3] = tags[i][1]-4 /\ tags[i][3] <= view[i]
RestartOrder ==
    /\ wal \in tags[A][1]..stored[A]
    /\ phase \in {"open","launch"} => A \notin online
    /\ A \notin online =>
         /\ interrupt = 1 /\ Tip = 10 /\ checkpoint = 6 /\ view[A] = 4
         /\ stored[A] = 9 /\ wal = 9 /\ app[A] = 8 /\ ~replaying
    /\ info = IF A \notin online /\ phase # "open" THEN 8 ELSE 0
    /\ replaying =>
         /\ interrupt = 1 /\ A \in online /\ Tip = 10 /\ checkpoint = 6
         /\ stored[A] = 9 /\ wal = 9 /\ app[A] = 8
ViewsOrder ==
    /\ RestartOrder
    /\ Tip <= checkpoint + 4 /\ \A i \in Peers : PeerOrder(i)
    /\ stalled => laggers = 2 /\ Tip = 8 /\ checkpoint = 5 /\ view[B] = 4
    /\ Len(votes) = IF Tip = 8 THEN 0 ELSE Tip-9
    /\ \A j \in DOMAIN decisions :
          /\ decisions[j].anchor = j+4
          /\ decisions[j].yes = IF j <= 2 THEN {2,3,4} ELSE {1,3,4}
    /\ \A j \in DOMAIN votes : votes[j] = IF j = 1 THEN {2,3,4} ELSE {1,3,4}
    /\ Step > 0 => rows[Step] = Observation(Step-1)
ViewsSpec == Init /\ [][Next]_vars /\ WF_vars(Next)
ViewsProgress ==
    /\ [][Tip' >= Tip /\ checkpoint' >= checkpoint /\ wal' >= wal /\
           \A i \in Peers : view'[i] >= view[i] /\ stored'[i] >= stored[i] /\ app'[i] >= app[i]]_vars
    /\ ((Exporting /\ rows = <<>>) ~> (phase = "done" /\ Step = 5+laggers+staged+2*interrupt /\ Tip = 12))
ViewsReport ==
    IF phase = "done" /\ (Exporting \/ rows \in Logs)
    THEN PrintT("ETNA " \o ToString(rows)) ELSE TRUE
==========================================================================
