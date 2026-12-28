------------------------ MODULE PrunedJoinTrace ------------------------
EXTENDS Etna, TLC, TraceData
VARIABLES root, offset, stage, local, history

\* DATA-5.4-6/8. The first window of HaltedJoin models the imported
\* checkpoint (41 -> root) and its two replayed blocks. The validators
\* are already held at root+4. Sample their suffix separately before
\* reading readiness. This does not identify which peer supplied a block.
Base == root + offset
Tip == root + 4
Shifted(h) == (h + root) - 41
PeerMask(h) == IF h < Base THEN 7 ELSE 15
Row(event,h,base,mask,meta,commit,first,floor,matched) ==
    <<root,offset,event,h,base,mask,meta,commit,first,floor,matched>>
ReplayRow(h) == Row(5,h,Base,PeerMask(h),0,0,0,0,0)
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit ==
    /\ Init /\ cfg.join = "three" /\ cfg.fault = "none"
    /\ root \in 3..4 /\ offset \in 1..2
    /\ Exporting => root = offset + 2
    /\ stage = "running" /\ local = 0
    /\ history = <<Row(1,Base-1,1,15,0,0,0,0,0)>> /\ Compatible

\* Peer 3 is stopped. Reopening its pruned copy still exposes evidence
\* metadata and a canonical commit, but no block body below its base.
Prune ==
    /\ stage = "running" /\ stage' = "offline"
    /\ history' = Append(history,Row(2,Base-1,Base,0,1,1,0,0,0))
    /\ UNCHANGED <<vars,local>>
RejoinPeer ==
    /\ stage = "offline" /\ stage' = "joining"
    /\ history' = Append(history,Row(3,Base-1,Base,PeerMask(Base-1),0,0,0,0,0))
    /\ UNCHANGED <<vars,local>>
Bootstrap ==
    /\ stage = "joining" /\ ~Trusted /\ Next
    /\ boot'.crash = "none" /\ ~c'.waitedForRecord
    /\ c'.matched # c.matched => s.phase \in {"checking","full"}
    /\ UNCHANGED <<stage,c.final,c.included,inbox>>
    /\ IF boot.stage = "start"
       THEN /\ local' = Shifted(boot'.prefix)
            /\ history' = Append(history,Row(4,local',0,0,0,0,0,0,Shifted(boot'.published)))
       ELSE IF Applied' > Applied
            THEN /\ local' = Shifted(Applied')
                 /\ history' = Append(history,ReplayRow(local'))
            ELSE UNCHANGED <<local,history>>
Suffix ==
    /\ stage = "joining" /\ Trusted /\ local < Tip
    /\ local' = local + 1 /\ PeerMask(local') # 0
    /\ history' = Append(history,ReplayRow(local'))
    /\ UNCHANGED <<vars,stage>>
Ready ==
    /\ stage = "joining" /\ Trusted /\ local = Tip
    /\ stage' = "ready"
    /\ history' = Append(history,Row(6,local,Base,PeerMask(local),0,0,
                                    Shifted(boot.oldest),root,Shifted(c.matched.height)))
    /\ UNCHANGED <<vars,local>>
TraceNext ==
    /\ UNCHANGED <<root,offset>>
    /\ Prune \/ RejoinPeer \/ Bootstrap \/ Suffix \/ Ready
    /\ Compatible'
JoinOrder ==
    /\ \A i \in DOMAIN history :
         LET row == history[i] IN
         /\ row[3] = 2 => row[6] = 0 /\ row[7] = 1 /\ row[8] = 1
         /\ row[3] \in {3,5,6} =>
              /\ row[5] = Base /\ row[6] = (IF row[4] < Base THEN 7 ELSE 15)
         /\ row[3] = 5 => row[4] = history[i-1][4]+1
    /\ stage = "ready" =>
         LET last == history[Len(history)] IN
         /\ local = root + 4 /\ last[9] = root-1 /\ last[10] = root /\ last[11] = root
Report ==
    IF stage = "ready" /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
========================================================================
