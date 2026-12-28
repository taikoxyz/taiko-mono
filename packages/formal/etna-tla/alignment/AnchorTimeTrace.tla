------------------------ MODULE AnchorTimeTrace --------------------------
EXTENDS Etna, TLC, TraceData
VARIABLES trial, delta, ms, pause, suspect, history

\* Refine a single call of confirm_anchor. Only the local RPC samples
\* change here. This is a component trace, separate from Next.
\* The client target 67 maps to Target.number 101. Its timestamp is
\* measured relative to block 65, with 12 s between 65 and 66.
\* Replies 1 and 5 supply heads 66 and 65. Reply 2 is an RPC error.
\* Replies 3 and 4 finalize the target with a matching or different hash.
Cases ==
    << <<12,1,1,1,1,1,1,1>>, <<13,1,1,1,1,1,1,1,1>>,
       <<14,1,1,1,1,1,1,1,3>>, <<12,1,1,1,1,1,1,3>>,
       <<12,1,1,1,1,1,2,1,1>>, <<12,1,1,1,1,1,5,1,3>>,
       <<13,4,4,4,4,4,4,4>>, <<13,4,4,4,4,4,1,4,4>>,
       <<12,1,1,1,1,4,4,4>>, <<12,1,1,1,2,1,1,1,1>> >>
\* For replay, take just the label and offset from each first row.
\* Any of the five RPC samples may arrive next, including sequences
\* outside Cases. Compatible constrains the resulting observations.
InitialSamples ==
    IF Exporting THEN {<<i, Head(Cases[i])>> : i \in DOMAIN Cases}
    ELSE {<<log[1][1], log[1][3]>> : log \in Logs}
Allowed(i) ==
    IF ~Exporting THEN 1..5
    ELSE IF i < Len(Cases[trial]) THEN {Cases[trial][i+1]} ELSE {}
Sample(reply) ==
    CASE reply = 1 -> OwnL1(100,"unknown")
      [] reply = 5 -> OwnL1(99,"unknown")
      [] reply = 2 -> [view EXCEPT !.reply = "unreachable"]
      [] reply = 3 -> OwnL1(101,"h101")
      [] reply = 4 -> OwnL1(101,"other")

\* A lagging L1 can still exclude the proposed timestamp. Other pending
\* samples clear any previous suspicion. A conflicting hash and an
\* impossible timestamp contribute to the same five-second window.
TooEarly ==
    /\ view.reply = "ok" /\ ~Final
    /\ delta < (IF view.finalized = 100 THEN 12 ELSE 0) + (Target.number - view.finalized)
OffChainRead == Verdict("X") = "halted" \/ TooEarly
TraceInit ==
    /\ Init /\ cfg.l1 = "lag" /\ cfg.sameAnchor /\ cfg.peerX /\ cfg.elReady
    /\ \E pair \in InitialSamples : trial = pair[1] /\ delta = pair[2]
    /\ ms = 0 /\ pause = 100
    /\ suspect = <<>> /\ history = <<>>

Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
Complete ==
    ms >= 12000 \/ (history # <<>> /\ history[Len(history)][8] # 0)
TraceNext ==
    /\ ~Complete
    /\ UNCHANGED <<cfg,p,chain,f,c,s,inbox,jobs,boot,w,trial,delta>>
    /\ \E reply \in Allowed(Len(history)+1) :
          /\ view' = Sample(reply)
          /\ suspect' = IF ~OffChainRead' THEN <<>>
                        ELSE IF suspect = <<>> THEN <<ms>> ELSE suspect
          /\ LET outcome == IF Confirmed' THEN 1
                            ELSE IF OffChainRead' /\ ms >= Head(suspect') + 5000
                                 THEN IF TooEarly' THEN 2 ELSE 3
                                 ELSE 0
             IN history' = Append(history, <<trial,Len(history)+1,delta,reply,ms,
                   IF view'.reply = "ok" /\ ~Final' THEN view'.finalized-34 ELSE 0,
                   IF Final' THEN Target.number-34 ELSE 0, outcome>>)
    /\ ms' = ms + pause /\ pause' = IF pause < 2500 THEN 2 * pause ELSE 5000
    /\ Compatible'

Window ==
    history # <<>> =>
        LET last == history[Len(history)]
        IN /\ last[8] = 1 <=> Confirmed
           /\ last[8] \in {2,3} => OffChainRead /\ last[5] >= Head(suspect) + 5000
           /\ last[8] = 2 => ~Final
           /\ last[8] = 3 => Final
Report ==
    IF Complete /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
============================================================================
