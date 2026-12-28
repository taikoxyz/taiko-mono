------------------------- MODULE ProofSuccessTrace --------------------------
EXTENDS PressureSteps
VARIABLES first, second, narrow, phase, ticket, verified, sent, rivals, observed

\* Two full jobs from one runner. Each competitor may publish the same
\* packet first. The first worker can start with a one-block budget.
SuccessInit ==
    /\ WindowInit(ProofWindow)
    /\ first \in 0..1 /\ second \in 0..1 /\ narrow \in 0..1
    /\ Exporting => ((first = second) = (narrow = 0))
    /\ phase = "progress" /\ ticket = "none" /\ verified = 0
    /\ sent = 0 /\ rivals = 0 /\ observed = <<>>

\* ref distinguishes an original job from a rebuild after L1 advances
\* without changing the checkpoint. Rust compares the full PreparedBatch.
Fresh == [packet |-> Packet(Frontier,Applied), ref |-> IF phase = "retry" THEN 1 ELSE 0]

Sample(event, outcome) ==
    LET job == event \in {2,3,4,7}
        same == IF event = 2 /\ phase = "retry" THEN ticket' = ticket ELSE FALSE
    IN observed' = Append(observed,
        <<first,second,narrow,event,IF job THEN ticket'.packet.parent.height-40 ELSE 0,
          IF job THEN ticket'.packet.tip.height-40 ELSE 0,verified',sent',rivals',outcome,
          Frontier'-40,c'.final.height-40,Applied'-40,Committed'.height-40,
          IF Within(Applied'+1, Committed') THEN 0 ELSE 1, IF same THEN 1 ELSE 0>>)

ResumeClient ==
    /\ phase = "progress" /\ PressureStep /\ Frontier' = Frontier
    /\ UNCHANGED <<verified,sent,rivals,ticket>>
    /\ IF Applied' > Applied
       THEN /\ phase' = IF Within(Applied'+1, Committed') THEN "progress" ELSE "prove"
            /\ Sample(IF Applied' = 42 THEN 1 ELSE Applied'-38, 0)
       ELSE UNCHANGED <<phase,observed>>

\* A configured worker limit fails a task with INVALID_REQUEST. The
\* provider reports Temporary, leaving the job on the same runner.
Refuse ==
    /\ phase = "prove" /\ verified = 0 /\ narrow = 1
    /\ ticket' = Fresh /\ phase' = "retry"
    /\ UNCHANGED <<vars,history,verified,sent,rivals>>
    /\ Sample(7,3)

Ready ==
    /\ \/ phase = "prove" /\ (verified > 0 \/ narrow = 0)
       \/ phase = "retry"
    /\ ticket' = IF phase = "retry" THEN ticket ELSE Fresh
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
    /\ UNCHANGED <<first,second,narrow>>
    /\ ResumeClient \/ Refuse \/ Ready \/ CompeteFirst \/ ReturnProof
    /\ Exporting \/ \E log \in Logs :
         Len(observed') <= Len(log) /\ observed' = SubSeq(log,1,Len(observed'))

SuccessOrder ==
    /\ SwitchOrigin
    /\ sent+rivals <= verified /\ verified <= 2
    /\ Frontier = 40+2*(sent+rivals)
    /\ phase \in {"compete","return"} =>
         /\ ticket.packet.parent.height = 38+2*verified /\ ticket.packet.tip.height = Applied
         /\ ticket.packet = Packet(ticket.packet.parent.height, Applied)
    /\ phase = "done" =>
         /\ verified = 2 /\ rivals = first+second /\ sent = 2-rivals
         /\ Frontier = 44 /\ c.final.height = 42 /\ Applied = 44
    /\ \A i \in DOMAIN observed :
         LET row == observed[i]
             prev == observed[IF i = 1 THEN 1 ELSE i-1]
             event == row[4]
         IN /\ row[14] <= row[12] /\ row[12] <= row[11]
            /\ row[15] = (IF event = 5 THEN 0 ELSE 1)
            /\ row[13] = (IF event = 5 THEN 3 ELSE row[14]+2)
            /\ row[16] = (IF event = 2 /\ prev[4] = 7 THEN 1 ELSE 0)
            /\ event = 7 =>
                 /\ prev[4] = 1 /\ narrow = 1 /\ SubSeq(row,5,10) = <<0,2,0,0,0,3>>
                 /\ SubSeq(row,11,15) = SubSeq(prev,11,15)
            /\ event = 2 =>
                 /\ prev[4] = (IF prev[7] = 1 THEN 6 ELSE IF narrow = 1 THEN 7 ELSE 1)
                 /\ row[5] = row[11] /\ row[6] = row[5]+2
                 /\ row[7] = prev[7]+1 /\ row[8]+row[9] = prev[7]
            /\ event = 3 => prev[4] = 2 /\ row[9] = prev[9]+1 /\ row[8] = prev[8]
            /\ event = 4 =>
                 /\ prev[4] \in {2,3} /\ SubSeq(row,5,7) = SubSeq(prev,5,7)
                 /\ row[11] = row[6] /\ row[12] = row[5] /\ row[9] = prev[9]
                 /\ row[10] = IF prev[4] = 3 THEN 2 ELSE 1
                 /\ row[8] = prev[8] + (IF prev[4] = 3 THEN 0 ELSE 1)
            /\ event \in {5,6} => prev[4] = event-1 /\ row[14] = 2 /\ row[12] = 2

Report ==
    IF phase = "done" /\ (Exporting \/ observed \in Logs)
    THEN PrintT("ETNA " \o ToString(observed))
    ELSE TRUE
=============================================================================
