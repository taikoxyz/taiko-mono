--------------------------- MODULE PeerHeadTrace --------------------------
EXTENDS PeerPoolTrace
VARIABLES headTip, views
headVars == <<peerVars,headTip,views>>

\* Use the same execution, selection and resubmission steps. In the split
\* path the peer can read the candidate by hash before selecting its head.
HeadInit == PeerInit /\ headTip = Frontier-40 /\ views = <<>>
Stored == IF prepared = 0 THEN <<0,0,0,0>> ELSE <<prepared,receipt,nonce,Frontier-40>>

HeadNext ==
    /\ PeerStep
    /\ headTip' = IF prepared' = 0 \/ blocks' > 0 THEN Frontier'-40 ELSE headTip
    /\ IF prepared' > prepared
       THEN views' = Append(views, PeerRead(5,headTip') \o Stored')
       ELSE IF Len(samples') > Len(samples)
            THEN views' = Append(views, samples'[Len(samples')] \o Stored')
            ELSE UNCHANGED views
    /\ Exporting \/ \E log \in Logs :
          Len(views') <= Len(log) /\ views' = SubSeq(log,1,Len(views'))

\* A hash lookup follows execution. The sending account, Inbox and pool
\* at the current head must still agree with the common parent.
ExpectedView(i) ==
    LET n == IF i-1 < depth THEN i-1 ELSE depth
        winner == IF route = 2 THEN 1 ELSE 2
        candidate == IF n = 0 THEN <<0,0,0,0>> ELSE <<n,winner,1,4>>
        canonical == IF i = 1 THEN ExpectedPeer(1)
                     ELSE IF i <= depth+1 THEN [ExpectedPeer(1) EXCEPT ![4] = 5]
                     ELSE ExpectedPeer(i-depth)
    IN canonical \o candidate

HeadOrder ==
    /\ Len(views) = Len(samples) + prepared
    /\ \A i \in DOMAIN views : views[i] = ExpectedView(i)
    /\ Len(samples) > 0 => headTip = (IF blocks = 0 THEN prefix ELSE 4)

HeadSpec == HeadInit /\ [][HeadNext]_headVars /\ WF_headVars(HeadNext)
HeadProgress == PeerImportProgress /\ ((Exporting /\ prepared = depth) ~> (blocks = depth))
HeadReport ==
    IF tried = {1,2} /\ (Exporting \/ views \in Logs)
    THEN PrintT("ETNA " \o ToString(views)) ELSE TRUE
============================================================================
