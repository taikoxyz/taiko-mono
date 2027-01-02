---------------------- MODULE PromotionTrace ----------------------
EXTENDS RejoinTrace
VARIABLES initial, target, poll, cut, samples

\* Observe the prefix of modes 3 and 4 through the first cold handshake.
\* poll and cut identify the writes before keyReady and exec respectively.
\* Keep the actual initial and target heights, including a longer prefix
\* in the independent schedules. Only zero, H-1 and H appear on disk here.
Schedules == IF Exporting THEN {<<7,7>>, <<7,11>>}
             ELSE {<<7,7>>, <<7,12>>, <<1001,1001>>, <<1001,1006>>}
PromotionInit ==
    /\ TraceInit /\ Rebuilt
    /\ \E <<a,b>> \in Schedules : initial = a /\ target = b
    /\ First <=> initial = target
    /\ poll \in 4..5 /\ cut \in poll..5
    /\ samples = <<>>

Height(h) == IF h = 0 THEN 0 ELSE target - (PendingHeight - h)
\* Gates 0, 1 and 2 mean no poll, wait and release. Opening records
\* the decision made with the old (still absent) ownership marker.
Sample(event, gate, result, replayed) ==
    samples' = Append(samples, <<initial,target,poll,cut,event,
        Height(r'.head),Height(r'.disk.block),Height(r'.disk.state),gate,result,replayed>>)
Gate(can) == IF can THEN 2 ELSE 1
RecordStep ==
    CASE r'.signal /\ ~r.signal -> Sample(6,Gate(CanLoad),0,0)
      [] r'.stage = r.stage -> UNCHANGED samples
      [] r'.stage = "observer" -> Sample(1,Gate(CanLoad'),0,0)
      [] r'.stage = "stored" -> Sample(2,Gate(CanLoad'),0,0)
      [] r'.stage = "responded" -> Sample(3,Gate(CanLoad'),0,0)
      [] r'.stage = "synced" -> Sample(4,0,0,0)
      [] r'.stage = "saved" -> Sample(5,0,0,0)
      [] r'.stage = "opening" -> Sample(7,Gate(CanLoad),0,0)
      [] r'.stage \in {"joined","blocked"} ->
            Sample(8,0,IF r'.key THEN 1 ELSE 2,PendingReplay.blocks)
      [] OTHER -> UNCHANGED samples

Terminal == r.stage \in {"joined","blocked"}
PromotionNext ==
    /\ ~Terminal /\ UNCHANGED <<initial,target,poll,cut>>
    /\ RejoinStep
    /\ r.stage = "synced" =>
         (r'.stage = "saved" <=> (IF r.signal THEN cut = 5 ELSE poll = 5))
    /\ RecordStep
    /\ Exporting \/ \E allowed \in Logs :
         Len(samples') <= Len(allowed) /\ samples' = SubSeq(allowed,1,Len(samples'))

\* Weak fairness covers the scripted peers, writes and launcher steps.
\* Only unconstrained exports require progress. A blocked handshake
\* completes the comparison without establishing a successful rejoin.
promotionVars == <<mode,r,history,initial,target,poll,cut,samples>>
PromotionSpec == PromotionInit /\ [][PromotionNext]_promotionVars /\ WF_promotionVars(PromotionNext)
PromotionProgress == <> (~Exporting \/ Terminal)
SuccessfulRecovery == <> (r.stage = "joined")

Order == CASE cut = 4 -> <<1,2,3,4,6,7,8>>
           [] poll = 4 -> <<1,2,3,4,6,5,7,8>>
           [] OTHER -> <<1,2,3,4,5,6,7,8>>
PromotionOrder ==
    LET prior == IF initial = target THEN 0 ELSE target-1
        failed == ~InitialReplay /\ initial = target /\ cut = 4
    IN /\ Terminal <=> Len(samples) = Len(Order)
       /\ Terminal => ((r.stage = "blocked") <=> failed)
       /\ Exporting /\ ~Terminal => ENABLED PromotionNext
       /\ \A i \in DOMAIN samples :
           LET row == samples[i]
               e == Order[i]
               saved == e = 5 \/ (e = 6 /\ poll = 5) \/ (e = 7 /\ cut = 5)
                        \/ (e = 8 /\ ~failed)
           IN /\ SubSeq(row,1,5) = <<initial,target,poll,cut,e>>
              /\ row[6] = (IF e < 4 THEN target-1 ELSE target)
              /\ row[7] = (IF e = 1 THEN prior ELSE target)
              /\ row[8] = (IF saved THEN target ELSE prior)
              /\ row[9] = (IF e < 4 THEN 1 ELSE IF e \in {6,7} THEN 2 ELSE 0)
              /\ row[10] = (IF e # 8 THEN 0 ELSE IF failed THEN 2 ELSE 1)
              /\ row[11] = (IF e = 8 /\ cut = 4 /\ ~failed THEN 1 ELSE 0)
PromotionReport ==
    IF Terminal /\ (Exporting \/ samples \in Logs)
    THEN PrintT("ETNA " \o ToString(samples))
    ELSE TRUE
=========================================================================
