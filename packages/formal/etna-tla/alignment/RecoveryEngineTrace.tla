----------------------- MODULE RecoveryEngineTrace ----------------------
EXTENDS Naturals, Sequences, TLC, TraceData

\* Subtract the common checkpoint 126 from the store heights. A zero
\* safe request names the unknown hash. A finalized tag of zero is the
\* actual genesis block. The all-zero request records no explicit FCU.
VARIABLES input, phase, payload, before, request, tags, rows
vars == <<input,phase,payload,before,request,tags,rows>>
Step == Len(rows)
Accepted == input[1] = 1
Live == input[2] = 1
Replay == input[3] = 1
Missing == input[4] = 1
Idle == <<0,0,0>>

Init ==
    /\ input \in {<<0,0,1,0>>, <<0,0,1,1>>, <<1,0,1,0>>, <<1,1,0,0>>, <<1,1,1,0>>}
    /\ Exporting \/ input \in {SubSeq(log[1],1,4) : log \in Logs}
    /\ phase = "submit" /\ payload = 0 /\ before = Idle
    /\ request = Idle /\ tags = <<4,4,0>> /\ rows = <<>>

\* An accepted proposal can have an executed payload without a head
\* update. A cold FinalizeBlock resubmits the decided payload.
Submit ==
    /\ payload' = CASE Step = 0 /\ Accepted -> 5
                    [] Step = 2 /\ Replay -> 5
                    [] Step = 3 -> 6
                    [] OTHER -> 0
    /\ phase' = "issue" /\ UNCHANGED <<before,request,tags,rows>>
Issue ==
    /\ before' = tags
    /\ request' = CASE Step = 0 /\ Live -> <<5,5,1>>
                    [] Step = 2 /\ Replay -> <<5,IF Missing THEN 0 ELSE 5,1>>
                    [] Step = 3 -> <<6,6,2>>
                    [] OTHER -> Idle
    /\ phase' = "apply" /\ UNCHANGED <<payload,tags,rows>>
Apply ==
    LET h == request[1]
        safe == IF request[2] = 0 THEN tags[2] ELSE request[2]
    IN /\ tags' = IF h = 0 THEN tags ELSE <<h,safe,request[3]>>
       /\ phase' = "read" /\ UNCHANGED <<payload,before,request,rows>>
Read ==
    /\ rows' = Append(rows,input \o <<Step,payload>> \o before \o request \o tags)
    /\ Exporting \/ \E log \in Logs :
          Len(rows') <= Len(log) /\ rows' = SubSeq(log,1,Len(rows'))
    /\ phase' = "submit" /\ UNCHANGED <<payload,before,request,tags>>
Next ==
    /\ Step < 4 /\ UNCHANGED input
    /\ CASE phase = "submit" -> Submit
         [] phase = "issue" -> Issue
         [] phase = "apply" -> Apply
         [] phase = "read" -> Read

\* Compare both samples to the expected boundaries independently of
\* Apply. A repeated FCU still has a request when the tags stay put.
EngineOrder ==
    LET head == IF Step = 3 THEN 6 ELSE IF Step = 2 \/ Live THEN 5 ELSE 4
        prior == IF Step = 3 \/ (Live /\ Step > 0) THEN 5 ELSE 4
        sent == (Step = 0 /\ Live) \/ (Step = 2 /\ Replay) \/ Step = 3
        expected == IF sent THEN <<head,IF Step = 2 /\ Missing THEN 0 ELSE head,head-4>> ELSE Idle
    IN /\ tags[3] <= tags[2] /\ tags[2] <= tags[1]
       /\ phase = "read" =>
           /\ payload = IF Step = 0 /\ Accepted THEN 5 ELSE expected[1]
           /\ before = <<prior,IF Missing /\ Step = 3 THEN 4 ELSE prior,prior-4>>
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
