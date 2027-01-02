----------------------- MODULE RecoveryEngineTrace ----------------------
EXTENDS Naturals, Sequences, TLC, TraceData

\* Subtract the common checkpoint 126 from the store heights. A zero
\* safe request names the unknown hash. A finalized tag of zero is the
\* actual genesis block. The all-zero request records no explicit FCU.
VARIABLES input, phase, restored, payload, before, request, tags, rows
vars == <<input,phase,restored,payload,before,request,tags,rows>>
Step == Len(rows)
Accepted == input[1] = 1
Live == input[2] = 1
Replay == input[3] = 1
Missing == input[4] = 1
Idle == <<0,0,0>>
NoRead == <<0,0,0,0>>
Streams == {<<0,0,1,0>>, <<0,0,1,1>>, <<1,0,1,0>>, <<1,1,0,0>>, <<1,1,1,0>>}

Init ==
    /\ input \in {stream \o <<r>> : stream \in Streams, r \in {0,1,3}}
    /\ Exporting \/ input \in {SubSeq(log[1],1,5) : log \in Logs}
    /\ phase = "submit" /\ restored = NoRead /\ payload = 0 /\ before = Idle
    /\ request = Idle /\ tags = <<4,4,0>> /\ rows = <<>>

\* The fifth input selects no restart, a restart after the cut, or one after
\* replay. Read the public tags and the states held at 4 and 5 before
\* another payload build can send forkchoice to the restarted node.
Restart ==
    /\ restored' = tags \o <<IF tags[1] = 4 THEN 1 ELSE 3>>
    /\ phase' = "submit" /\ UNCHANGED <<payload,before,request,tags,rows>>

\* An accepted proposal can have an executed payload without a head
\* update. A cold FinalizeBlock resubmits the decided payload.
Submit ==
    /\ payload' = CASE Step = 0 /\ Accepted -> 5
                    [] Step = 2 /\ Replay -> 5
                    [] Step = 3 -> 6
                    [] OTHER -> 0
    /\ phase' = "issue" /\ UNCHANGED <<restored,before,request,tags,rows>>
Issue ==
    /\ before' = tags
    /\ request' = CASE Step = 0 /\ Live -> <<5,5,1>>
                    [] Step = 2 /\ Replay -> <<5,IF Missing THEN 0 ELSE 5,1>>
                    [] Step = 3 -> <<6,6,2>>
                    [] OTHER -> Idle
    /\ phase' = "apply" /\ UNCHANGED <<restored,payload,tags,rows>>
Apply ==
    LET h == request[1]
        safe == IF request[2] = 0 THEN tags[2] ELSE request[2]
    IN /\ tags' = IF h = 0 THEN tags ELSE <<h,safe,request[3]>>
       /\ phase' = "read" /\ UNCHANGED <<restored,payload,before,request,rows>>
Read ==
    /\ rows' = Append(rows,input \o <<Step>> \o restored \o <<payload>>
                       \o before \o request \o tags)
    /\ Exporting \/ \E log \in Logs :
          Len(rows') <= Len(log) /\ rows' = SubSeq(log,1,Len(rows'))
    /\ phase' = IF Step + 1 = input[5] THEN "restart" ELSE "submit"
    /\ restored' = NoRead /\ UNCHANGED <<payload,before,request,tags>>
Next ==
    /\ Step < 4 /\ UNCHANGED input
    /\ CASE phase = "restart" -> Restart
         [] phase = "submit" -> Submit
         [] phase = "issue" -> Issue
         [] phase = "apply" -> Apply
         [] phase = "read" -> Read

\* Compare all samples to the expected boundaries independently of
\* Apply. A repeated FCU still has a request when the tags stay put.
EngineOrder ==
    LET head == IF Step = 3 THEN 6 ELSE IF Step = 2 \/ Live THEN 5 ELSE 4
        prior == IF Step = 3 \/ (Live /\ Step > 0) THEN 5 ELSE 4
        priorTags == <<prior,IF Missing /\ Step = 3 THEN 4 ELSE prior,prior-4>>
        cold == IF Step \in {1,3} /\ Step = input[5]
                THEN priorTags \o <<IF prior = 5 THEN 3 ELSE 1>> ELSE NoRead
        sent == (Step = 0 /\ Live) \/ (Step = 2 /\ Replay) \/ Step = 3
        expected == IF sent THEN <<head,IF Step = 2 /\ Missing THEN 0 ELSE head,head-4>> ELSE Idle
    IN /\ tags[3] <= tags[2] /\ tags[2] <= tags[1]
       /\ phase = "read" =>
           /\ payload = IF Step = 0 /\ Accepted THEN 5 ELSE expected[1]
           /\ before = priorTags /\ restored = cold
           /\ request = expected
           /\ tags = <<head,IF Missing /\ Step = 2 THEN 4 ELSE head,head-4>>
EngineSpec == Init /\ [][Next]_vars /\ WF_vars(Next)
EngineProgress ==
    /\ [][\A i \in 1..3 : tags'[i] >= tags[i]]_vars
    /\ ((Exporting /\ rows = <<>>) ~> (Step = 4 /\ tags = <<6,6,2>>))
EngineReport ==
    IF Step = 4 /\ (Exporting \/ rows \in Logs)
    THEN PrintT("ETNA " \o ToString(rows)) ELSE TRUE
==========================================================================
