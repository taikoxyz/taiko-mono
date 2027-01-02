----------------------- MODULE FinalReorgTrace -----------------------
EXTENDS ReorgTrace
VARIABLES depthB, late, finalDepth, views
viewVars == <<forkVars,depthB,late,finalDepth,views>>
ViewInput == ReorgInput \o <<depthB,late>>
ViewCount == IF depthB = 1 THEN 3 ELSE 4
ViewInit ==
    /\ ReorgInit /\ route = 2 /\ branch \in 0..1
    /\ depthB \in {1,3} /\ late \in 0..1
    /\ late = 1 => branch = 1 /\ depthB = 3
    /\ Exporting \/ ViewInput \in {SubSeq(log[1],1,6) : log \in Logs}
    /\ finalDepth = 0 /\ views = <<>>

\* The common parent can already carry a finalized landing. Finalizing
\* an empty sibling still advances the L1 header, even at the same cut.
\* ResubmitTrace's sampled finalTag stays on its original observer.
\* The node reads c.final at finalDepth on the selected branch.
KeepWork ==
    UNCHANGED <<cfg,p,chain,f,view,s,inbox,jobs,boot,w,history,prefix,rounds,route,phase,
                proof,quotes,covered,sends,pool,nonce,receipt,paid,finalTag,peerPool,polled,observed,
                depth,prepared,blocks,held,tried,rejected,samples,head,archived,sibling,limbo,forkRows>>
SealPrefix ==
    /\ Len(forkRows) = 1 /\ prepared = 0 /\ c.final.height < Frontier
    /\ FinalizeLanding /\ common' = [common EXCEPT !.cut = c']
    /\ KeepWork /\ UNCHANGED <<finalDepth,views>>
SealB ==
    /\ head = 2 /\ finalDepth < depthB
    /\ Len(views) = (IF finalDepth = 0 THEN 2 ELSE 3)
    /\ finalDepth' = IF finalDepth = 0 THEN 1 ELSE depthB
    /\ IF (late = 0 \/ finalDepth' = depthB) /\ Frontier > c.final.height
       THEN FinalizeLanding
       ELSE UNCHANGED c
    /\ KeepWork /\ UNCHANGED <<common,views>>

\* r is a height above the common parent. Check the finalized height
\* before classifying the hash. 1 pending, 2 canonical, 3 off-chain.
Classify(id,r) ==
    CASE r > finalDepth -> 1 [] id = head -> 2 [] OTHER -> 3
ReadViews ==
    /\ Len(forkRows) >= 3 /\ Len(views) < ViewCount
    /\ Len(views) = (CASE head = 1 -> 0 [] finalDepth = 0 -> 1 [] finalDepth = 1 -> 2 [] OTHER -> 3)
    /\ UNCHANGED <<forkVars,finalDepth>>
    /\ views' = Append(views,ViewInput \o
        <<Len(views)+1,head,Frontier-40,finalDepth,c.final.height-40,
          inbox.records[c.final.height].parent-40,
          Classify(1,1),Classify(1,depth),Classify(2,depthB)>>)
ViewAction ==
    \/ /\ UNCHANGED <<finalDepth,views>>
       /\ \/ /\ (Len(forkRows) # 1 \/ prepared > 0 \/ c.final.height = Frontier)
             /\ ImportA
          \/ ExecuteB
          \/ /\ Len(views) = 1 /\ SelectB
    \/ SealPrefix
    \/ SealB
    \/ ReadViews
ViewNext ==
    /\ UNCHANGED <<branch,depthB,late>> /\ ViewAction
    /\ Exporting \/ views' = views \/ \E log \in Logs :
          Len(views') <= Len(log) /\ views' = SubSeq(log,1,Len(views'))

ExpectedView(k) ==
    LET sealed == k >= 3 /\ branch = 1 /\ (k = 4 \/ late = 0)
    IN ViewInput \o <<k,IF k = 1 THEN 1 ELSE 2,IF k = 1 \/ branch = 1 THEN 4 ELSE prefix,
        CASE k < 3 -> 0 [] k = 3 -> 1 [] OTHER -> 3,
        IF sealed THEN 4 ELSE prefix,IF sealed THEN prefix ELSE 0,
        IF k >= 3 THEN 3 ELSE 1,IF k = 4 \/ (k = 3 /\ depth = 1) THEN 3 ELSE 1,
        IF k = ViewCount THEN 2 ELSE 1>>
ViewOrder ==
    /\ \A k \in DOMAIN views : views[k] = ExpectedView(k)
    /\ head # 0 => common.cut.final = common.cut.included
    /\ finalDepth # 0 => head = 2 /\ Len(views) >= 2
    /\ finalDepth = 3 => depthB = 3 /\ Len(views) >= 3
    /\ head = 2 /\ (finalDepth = 0 \/ (late = 1 /\ finalDepth = 1)) =>
          c.final = common.cut.final
    /\ finalDepth = depthB => head = 2 /\ c.final = c.included
ViewSpec == ViewInit /\ [][ViewNext]_viewVars /\ WF_viewVars(ViewNext)
ViewProgress ==
    /\ AHistory!Order /\ BHistory!Order /\ [][CheckpointOrder]_vars
    /\ ((Exporting /\ phase = "fill") ~> (Len(views) = ViewCount))
ViewReport ==
    IF Len(views) = ViewCount /\ (Exporting \/ views \in Logs)
    THEN PrintT("ETNA " \o ToString(views)) ELSE TRUE
==========================================================================
