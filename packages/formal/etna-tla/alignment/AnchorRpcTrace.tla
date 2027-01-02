------------------------ MODULE AnchorRpcTrace -------------------------
EXTENDS Etna, TLC, TraceData, AnchorClock
VARIABLES trial, inputs, index, ms, pause, suspect, stage, history, saved, calls

\* Refine the cold path of the anchor gate. Subtract 35 from L1
\* heights and 39 from L2 heights. The EL and ABCI stores start at 2.
\* One sample is a backend condition for one finality query and any
\* follow-up requests. The fixed proposal read always sees the old tip.
\* 1 raw lagging header, 2 JSON fallback, 3 RPC error, 4 confirmation,
\* 5 different canonical hash, 6 wrong numbered block, 7 inconsistent
\* raw header hash, 8 impossible timestamp from a lagging raw header,
\* 9 the same impossible timestamp reconstructed by JSON fallback.
Cases ==
    << <<4>>, <<1,4>>, <<2,4>>, <<3,4>>, <<5,5,4>>, <<6>>,
       <<5,5,5,5,5,5,5>>, <<7>>, <<9,9,9,9,9,9,9>> >>
Samples(log) ==
    LET reads == SelectSeq(log, LAMBDA r : r[3] = 1 /\ r[4] # 0)
    IN [i \in DOMAIN reads |-> reads[i][4]]
Experiments ==
    IF Exporting THEN {<<i,Cases[i]>> : i \in DOMAIN Cases}
    ELSE {<<log[1][1],Samples(log)>> : log \in Logs}

\* event 1 reads finality, 2 reads a numbered block and 3 requests its
\* raw header. A retry is observable even when a later read succeeds.
Old(i, event, sample, number) == <<trial,i,event,sample,number,saved.height,saved.anchor,calls,0>>
Reads(reply) ==
    LET i == Len(history) + 1
        tip == IF reply = 3 THEN 0 ELSE IF reply \in {1,2,7,8,9} THEN 65 ELSE 67
        query == Old(i,1,reply,tip)
    IN CASE tip = 0 -> <<query>>
         [] tip < Target.number-35 ->
              <<query,Old(i+1,2,reply,tip),Old(i+2,3,reply,tip)>>
         [] OTHER -> <<query,Old(i+1,2,reply,Target.number-35)>>

ViewAt(reply) ==
    CASE reply \in {1,2,8,9} -> OwnL1(100,"unknown")
      [] reply = 4 -> OwnL1(102,"h101")
      [] reply = 5 -> OwnL1(102,"other")
      [] OTHER -> [view EXCEPT !.reply = "unreachable"]
OffChainSample(reply) ==
    \/ Verdict("X")' = "halted"
    \/ /\ view'.reply = "ok" /\ ~Final'
       /\ ImpossibleTimestamp(IF reply \in {8,9} THEN 12 ELSE 0, view'.finalized, 12, Target.number)

TraceInit ==
    /\ Init /\ cfg.l1 = "lag" /\ cfg.sameAnchor /\ cfg.peerX /\ cfg.elReady
    /\ \E exp \in Experiments : trial = exp[1] /\ inputs = exp[2]
    /\ index = 1 /\ ms = 0 /\ pause = RetryStart /\ suspect = <<>>
    /\ stage = "proposal" /\ history = <<>>
    /\ saved = [height |-> 2, anchor |-> 65, halted |-> FALSE] /\ calls = 0
Reject ==
    /\ stage = "proposal" /\ ~CanAccept("X")
    /\ history' = <<Old(1,1,0,65), Old(2,4,0,0)>>
    /\ stage' = "reading" /\ UNCHANGED <<view,index,ms,pause,suspect,saved,calls>>
Probe ==
    /\ stage = "reading" /\ index \in DOMAIN inputs /\ UNCHANGED <<saved,calls>>
    /\ LET reply == inputs[index]
       IN /\ reply \in 1..9 /\ view' = ViewAt(reply)
          /\ suspect' = Conflicts(suspect,ms,OffChainSample(reply))
          /\ history' = history \o Reads(reply)
          /\ stage' = CASE reply \in {6,7} -> "integrity"
                        [] Confirmed' -> "confirmed"
                        [] Persistent(suspect',ms) -> "conflict"
                        [] OTHER -> "reading"
    /\ index' = index + 1
    /\ ms' = ms + pause /\ pause' = NextPause(pause)

\* Finalize executes one payload. Only Commit writes the height. Restart
\* reads the retained state in both the successful and the halted paths.
Finish ==
    /\ index > Len(inputs)
    /\ stage \in {"confirmed","pending","conflict","integrity","reopen"}
    /\ UNCHANGED <<view,index,ms,pause,suspect>>
    /\ LET event == CASE stage = "confirmed" -> 5
                      [] stage = "pending" -> 6
                      [] stage = "conflict" -> 7
                      [] stage = "integrity" -> 10
                      [] stage = "reopen" -> IF saved.halted THEN 9 ELSE 8
       IN /\ saved' = CASE stage = "pending" ->
                              [saved EXCEPT !.height = @ + 1, !.anchor = Target.number - 35]
                        [] stage \in {"conflict","integrity"} -> [saved EXCEPT !.halted = TRUE]
                        [] OTHER -> saved
          /\ calls' = IF stage = "confirmed" THEN calls + 1 ELSE calls
          /\ stage' = CASE stage = "confirmed" -> "pending"
                        [] stage = "reopen" -> "done"
                        [] OTHER -> "reopen"
          /\ history' = Append(history, <<trial,Len(history)+1,event,0,0,
                 saved'.height,saved'.anchor,calls',IF saved'.halted THEN 1 ELSE 0>>)

TraceNext ==
    /\ UNCHANGED <<cfg,p,chain,f,c,s,inbox,boot,w,jobs,trial,inputs>>
    /\ (Reject \/ Probe \/ Finish)
    /\ Exporting \/ \E log \in Logs :
        Len(history') <= Len(log) /\ history' = SubSeq(log,1,Len(history'))
Durable ==
    /\ saved.height \in 2..3 /\ saved.anchor = saved.height + 63
    /\ saved.halted => calls = 0 /\ saved.height = 2
    /\ calls \in 0..1 /\ (calls = 1 <=> (stage = "pending" \/ saved.height = 3))
    /\ stage \in {"reopen","done"} => (saved.halted <=> saved.height = 2)
    /\ Exporting /\ stage # "done" => ENABLED TraceNext
    /\ \A i \in DOMAIN history :
        LET r == history[i]
        IN /\ r[6] = 3 => /\ Confirmed /\ r[8] = 1 /\ r[9] = 0
                          /\ \E j \in 1..i : history[j][3] = 6
           /\ r[9] = 1 => r[6] = 2 /\ r[8] = 0
           /\ r[3] = 9 => r[9] = 1 /\ history[i-1][3] \in {7,10}
           /\ r[3] = 8 => r[6] = 3 /\ history[i-1][3] = 6
Report ==
    IF stage = "done" /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
========================================================================
