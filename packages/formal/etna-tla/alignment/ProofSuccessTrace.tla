------------------------- MODULE ProofSuccessTrace --------------------------
EXTENDS PressureSteps
VARIABLES first, second, mode, phase, ticket, verified, sent, rivals, calls, observed
successVars == <<vars,history,first,second,mode,phase,ticket,verified,sent,rivals,calls,observed>>

\* Two full jobs from one runner. Each competitor may publish the same
\* packet first. Mode 1 refuses the first job. Mode 2 loses the second
\* reply and restarts the service within the host's retry deadline.
\* Mode 3 lets the host time out before the lander resubmits.
SuccessInit ==
    /\ WindowInit(ProofWindow)
    /\ first \in 0..1 /\ second \in 0..1 /\ mode \in 0..3
    /\ Exporting => ((first = second) = (mode \in {0,2}))
    /\ phase = "progress" /\ ticket = "none" /\ verified = 0
    /\ sent = 0 /\ rivals = 0 /\ calls = 0 /\ observed = <<>>

\* ref distinguishes an original job from a rebuild after L1 advances
\* without changing the checkpoint. Rust compares the full PreparedBatch.
Retrying == phase \in {"retry","restored"}
Fresh == [packet |-> Packet(Frontier,Applied),
          ref |-> IF Retrying \/ phase \in {"down","offline","expired"} THEN 1 ELSE 0]

Sample(event, outcome) ==
    LET job == event \in {2,3,4,7,8,9,10,11}
        same == (event \in {9,10,11} \/ (event = 2 /\ Retrying)) /\ ticket' = ticket
    IN observed' = Append(observed,
        <<first,second,mode,event,IF job THEN ticket'.packet.parent.height-40 ELSE 0,
          IF job THEN ticket'.packet.tip.height-40 ELSE 0,verified',sent',rivals',outcome,
          Frontier'-40,c'.final.height-40,Applied'-40,Committed'.height-40,
          IF Within(Applied'+1, Committed') THEN 0 ELSE 1, IF same THEN 1 ELSE 0,calls'>>)

ResumeClient ==
    /\ phase = "progress" /\ PressureStep /\ Frontier' = Frontier
    /\ UNCHANGED <<verified,sent,rivals,ticket,calls>>
    /\ IF Applied' > Applied
       THEN /\ phase' = IF Within(Applied'+1, Committed') THEN "progress" ELSE "prove"
            /\ Sample(IF Applied' = 42 THEN 1 ELSE Applied'-38, 0)
       ELSE UNCHANGED <<phase,observed>>

\* A configured worker limit fails a task with INVALID_REQUEST. The
\* provider reports Temporary, leaving the job on the same runner.
Refuse ==
    /\ phase = "prove" /\ verified = 0 /\ mode = 1
    /\ ticket' = Fresh /\ phase' = "retry" /\ calls' = calls+1
    /\ UNCHANGED <<vars,history,verified,sent,rivals>>
    /\ Sample(7,3)

\* One call from the lander. The host is still waiting when the reply
\* disappears. No proof has reached the runner or advanced the Inbox.
LostReply ==
    /\ phase = "prove" /\ verified = 1 /\ mode >= 2
    /\ ticket' = Fresh /\ calls' = calls+1 /\ phase' = "down"
    /\ UNCHANGED <<vars,history,verified,sent,rivals>>
    /\ Sample(8,0)

\* The first retransmission finds the worker offline. The next POST
\* either reaches a restored service or waits until the host gives up.
RetryPost ==
    /\ phase \in {"down","offline"}
    /\ phase' = IF phase = "down" THEN "offline"
                ELSE IF mode = 3 THEN "expired" ELSE "restored"
    /\ ticket' = ticket
    /\ UNCHANGED <<vars,history,verified,sent,rivals,calls>>
    /\ IF phase' = "expired" THEN Sample(11,3)
       ELSE Sample(IF phase = "down" THEN 9 ELSE 10,0)

\* A temporary provider error ends one host task. Only the lander
\* can now retry. It retains the batch across the L1 block advance.
Resubmit ==
    /\ phase = "expired" /\ phase' = "restored"
    /\ calls' = calls+1 /\ UNCHANGED <<vars,history,verified,sent,rivals,ticket>>
    /\ Sample(10,0)

Ready ==
    /\ \/ phase = "prove" /\ (IF verified = 0 THEN mode # 1 ELSE mode < 2)
       \/ Retrying
    /\ ticket' = IF Retrying THEN ticket ELSE Fresh
    /\ calls' = IF phase = "restored" THEN calls ELSE calls+1
    /\ verified' = verified+1
    /\ phase' = IF (IF verified = 0 THEN first ELSE second) = 1 THEN "compete" ELSE "return"
    /\ UNCHANGED <<vars,history,sent,rivals>>
    /\ Sample(2,0)

Publish ==
    /\ VerdictAtL1(ticket.packet, Packet(Frontier,Applied), TRUE) = "ok"
    /\ Next /\ Frontier' = ticket.packet.tip.height
    /\ UNCHANGED <<history,verified,ticket>>

CompeteFirst ==
    /\ phase = "compete" /\ Publish
    /\ rivals' = rivals+1 /\ UNCHANGED sent
    /\ phase' = "return" /\ Sample(3,0)

\* 1 = Settled, 2 = Rebuild. A newer checkpoint already covering the
\* entire job is sufficient to skip sending, even before L1 finality.
ReturnProof ==
    /\ phase = "return"
    /\ UNCHANGED rivals
    /\ phase' = IF Applied = 42 THEN "progress" ELSE "done"
    /\ IF ticket.packet.tip.height <= Frontier
       THEN /\ UNCHANGED <<vars,history,verified,ticket,sent>>
            /\ Sample(4,2)
       ELSE /\ Publish /\ sent' = sent+1 /\ Sample(4,1)

SuccessNext ==
    /\ UNCHANGED <<first,second,mode>>
    /\ ResumeClient \/ Refuse \/ LostReply \/ RetryPost \/ Resubmit \/ Ready
       \/ (UNCHANGED calls /\ (CompeteFirst \/ ReturnProof))
    /\ Exporting \/ \E log \in Logs :
         Len(observed') <= Len(log) /\ observed' = SubSeq(log,1,Len(observed'))

SuccessOrder ==
    /\ SwitchOrigin
    /\ sent+rivals <= verified /\ verified <= 2
    /\ Frontier = 40+2*(sent+rivals)
    /\ phase \in {"compete","return"} =>
         /\ ticket.packet.parent.height = 38+2*verified /\ ticket.packet.tip.height = Applied
         /\ ticket.packet = Packet(ticket.packet.parent.height, Applied)
    /\ phase \in {"down","offline","expired","restored"} =>
         /\ ticket.packet = Packet(42,44) /\ ticket.ref = 0
         /\ verified = 1 /\ sent+rivals = 1
         /\ calls = (IF mode = 3 /\ phase = "restored" THEN 3 ELSE 2)
    /\ phase = "done" =>
         /\ calls = (IF mode \in {1,3} THEN 3 ELSE 2)
         /\ verified = 2 /\ rivals = first+second /\ sent = 2-rivals
         /\ Frontier = 44 /\ c.final.height = 42 /\ Applied = 44
    /\ \A i \in DOMAIN observed :
         LET row == observed[i]
             prev == observed[IF i = 1 THEN 1 ELSE i-1]
             event == row[4]
         IN /\ row[14] <= row[12] /\ row[12] <= row[11]
            /\ row[15] = (IF event = 5 THEN 0 ELSE 1)
            /\ row[13] = (IF event = 5 THEN 3 ELSE row[14]+2)
            /\ row[16] = (IF event \in {9,10,11} \/ (event = 2 /\ prev[4] \in {7,10}) THEN 1 ELSE 0)
            /\ row[17] = (IF i = 1 THEN 0 ELSE prev[17] +
                          (IF event \in {7,8} \/ (event = 2 /\ prev[4] # 10)
                              \/ (event = 10 /\ mode = 3) THEN 1 ELSE 0))
            /\ event \in {8,9,10,11} =>
                 /\ mode >= 2 /\ (event = 11 => mode = 3)
                 /\ prev[4] = CASE event = 8 -> 6
                                [] event = 9 -> 8
                                [] event = 11 -> 9
                                [] OTHER -> IF mode = 3 THEN 11 ELSE 9
                 /\ SubSeq(row,5,15) = <<2,4,1,1-first,first,IF event = 11 THEN 3 ELSE 0,2,2,4,2,1>>
            /\ event = 7 =>
                 /\ prev[4] = 1 /\ mode = 1 /\ SubSeq(row,5,10) = <<0,2,0,0,0,3>>
                 /\ SubSeq(row,11,15) = SubSeq(prev,11,15)
            /\ event = 2 =>
                 /\ prev[4] = (IF prev[7] = 1 THEN (IF mode >= 2 THEN 10 ELSE 6)
                                ELSE (IF mode = 1 THEN 7 ELSE 1))
                 /\ row[5] = row[11] /\ row[6] = row[5]+2
                 /\ row[7] = prev[7]+1 /\ row[8]+row[9] = prev[7]
            /\ event = 3 => prev[4] = 2 /\ row[9] = prev[9]+1 /\ row[8] = prev[8]
            /\ event = 4 =>
                 /\ prev[4] \in {2,3} /\ SubSeq(row,5,7) = SubSeq(prev,5,7)
                 /\ row[11] = row[6] /\ row[12] = row[5] /\ row[9] = prev[9]
                 /\ row[10] = IF prev[4] = 3 THEN 2 ELSE 1
                 /\ row[8] = prev[8] + (IF prev[4] = 3 THEN 0 ELSE 1)
            /\ event \in {5,6} => prev[4] = event-1 /\ row[14] = 2 /\ row[12] = 2

\* Restrict progress to the fixed recovery schedule. This says nothing
\* about a permanent outage or repeated timeouts.
SuccessSpec == SuccessInit /\ [][SuccessNext]_successVars /\ WF_successVars(SuccessNext)
SuccessProgress == (Exporting /\ phase = "down") ~> (phase = "done")

Report ==
    IF phase = "done" /\ (Exporting \/ observed \in Logs)
    THEN PrintT("ETNA " \o ToString(observed))
    ELSE TRUE
=============================================================================
