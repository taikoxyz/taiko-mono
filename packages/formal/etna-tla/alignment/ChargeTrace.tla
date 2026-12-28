----------------------------- MODULE ChargeTrace ----------------------------
EXTENDS PenaltyTrace
VARIABLES node, direct, counted, stage, rows

\* Both runs stop after 226. MissReturn's StopAt is the last vote
\* counted by a successor. An uncounted 226 has the same penalty input
\* as being offline one height earlier. Both keys sit outside fallback.
Entry(row, step, relayed) == <<node,direct,step,relayed>> \o row
Range(log, first) ==
    LET n == Len(log)-first+1
    IN [i \in 1..n |-> Entry(log[first+i-1],0,0)]

ChargeInit ==
    /\ PenaltyInit /\ MissReturn
    /\ node \in (IF Exporting THEN {4} ELSE {4,5})
    /\ direct \in 0..1 /\ counted \in 0..direct
    /\ StopAt = 225+counted
    /\ stage = "voted" /\ rows = Range(SubSeq(history,1,2),1)

\* Reveal the successor and then release the held envelope. Both reads
\* refer to the same immutable LastCommit and the same post-state.
ConfirmVote ==
    /\ stage = "voted" /\ stage' = "confirmed"
    /\ rows' = Append(rows,Entry(history[3],1,direct))
    /\ UNCHANGED <<vars,history>>
ReleaseVote ==
    /\ stage = "confirmed" /\ stage' = "released"
    /\ rows' = Append(rows,Entry(history[3],2,1))
    /\ UNCHANGED <<vars,history>>
ExposePrefix ==
    /\ stage = "released" /\ stage' = "resume"
    /\ rows' = rows \o Range(history,4)
    /\ UNCHANGED <<vars,history>>

\* The shared prefix checked every intermediate charge and snapshot
\* through 371. Use the live window for the second full store and return.
ResumeWindow ==
    /\ stage = "resume" /\ PenaltyNext
    /\ rows' = IF Len(history') = Len(history) THEN rows
               ELSE Append(rows,Entry(history'[Len(history')],0,0))
    /\ UNCHANGED stage

ChargeNext ==
    /\ UNCHANGED <<node,direct,counted>>
    /\ ConfirmVote \/ ReleaseVote \/ ExposePrefix \/ ResumeWindow
    /\ Exporting \/ \E log \in Logs :
         Len(rows') <= Len(log) /\ rows' = SubSeq(log,1,Len(rows'))

ChargeOrder ==
    /\ counted <= direct /\ history[3][2] = 1-counted
    /\ stage # "voted" =>
         /\ SubSeq(rows[3],3,8) = <<1,direct,227,1-counted,1-counted,1-counted>>
    /\ stage \in {"released","resume"} =>
         /\ SubSeq(rows[4],3,4) = <<2,1>>
         /\ SubSeq(rows[4],5,17) = SubSeq(rows[3],5,17)
    /\ stage = "resume" =>
         /\ Len(rows) = Len(history)+1
         /\ \A i \in 5..Len(rows) :
             LET row == rows[i]
                 h == row[5]
             IN /\ SubSeq(row,5,17) = history[i-1]
                /\ h = 256 => /\ row[8] = 29*counted /\ row[10] = counted
                               /\ row[13] = 6000+1620*counted
                               /\ row[16] = 1620*counted
                /\ h = 257 => row[9] = 1458 /\ row[10] = 0
                /\ h = 258 => row[14] = 1620*counted
                /\ h = 270 => row[9] = 1500 /\ row[10] = 1
                /\ h = 384 => row[13] = 7500 /\ row[16] = 1500
                /\ h = 386 => row[14] = 1500
    /\ CommitteeHeight = RotationTip => Len(rows) = 46

ChargeReport ==
    IF CommitteeHeight = RotationTip /\ (Exporting \/ rows \in Logs)
    THEN PrintT("ETNA " \o ToString(rows))
    ELSE TRUE
=============================================================================
