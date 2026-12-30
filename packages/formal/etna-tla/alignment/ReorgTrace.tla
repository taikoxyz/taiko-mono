----------------------------- MODULE ReorgTrace ----------------------------
EXTENDS PeerPoolTrace
VARIABLES branch, head, common, archived, sibling, limbo, forkRows
forkVars == <<peerVars,branch,head,common,archived,sibling,limbo,forkRows>>
ReorgInput == PeerInput \o <<branch>>
SnapshotAtHead == [cut |-> c, book |-> inbox, tx |-> receipt, spent |-> paid, used |-> nonce]
ReorgInit ==
    /\ PeerInit /\ branch \in 0..2
    /\ Exporting \/ ReorgInput \in {SubSeq(log[1],1,4) : log \in Logs}
    /\ head = 0 /\ limbo = 0 /\ forkRows = <<>>
    /\ common = SnapshotAtHead /\ archived = common /\ sibling = common

\* Project the same execution onto each branch separately. A keeps its
\* landing after it loses head status. B waits at the parent while A is
\* active. Neither branch can erase a record from its own history.
AHistory == INSTANCE Etna WITH c <- (IF head = 2 THEN archived.cut ELSE c),
                               inbox <- (IF head = 2 THEN archived.book ELSE inbox)
OnA == phase = "idle" /\ head # 2
BHistory == INSTANCE Etna WITH c <- (IF OnA THEN common.cut ELSE c),
                               inbox <- (IF OnA THEN common.book ELSE inbox)

ForkRead(e,submit) ==
    forkRows' = Append(forkRows, ReorgInput \o
        <<e,head',held',receipt',IF receipt' = 0 THEN 0 ELSE head',nonce',PendingNonce',
          paid',Frontier'-40,archived'.tx,sibling'.tx,submit>>)

\* Save the prefix before Mine advances the Inbox. A node can retain the
\* included blob in limbo only if it had this exact transaction in its pool.
ImportA ==
    /\ head = 0 /\ UNCHANGED <<depth,sibling>>
    /\ SelectLanding \/ PrepareImport \/ ImportHead
    /\ IF Len(samples') = Len(samples)
       THEN UNCHANGED <<head,common,limbo,archived,forkRows>>
       ELSE IF blocks' = 0
            THEN /\ common' = SnapshotAtHead' /\ UNCHANGED <<head,limbo,archived>>
                 /\ ForkRead(1,0)
            ELSE /\ head' = 1 /\ archived' = SnapshotAtHead' /\ UNCHANGED common
                 /\ limbo' = IF held = receipt' THEN held ELSE 0
                 /\ ForkRead(2,0)

\* Execute the sibling at the same heights without changing the canonical
\* receipt. Both fee versions carry the same proof and use the parent nonce.
ExecuteB ==
    /\ head = 1 /\ Len(forkRows) = 2
    /\ UNCHANGED <<peerVars,head,common,archived,limbo>>
    /\ IF branch = 0 THEN sibling' = common
       ELSE /\ BHistory!VerdictAtL1(proof,proof,TRUE) = "ok"
            /\ sibling' = [cut |-> [common.cut EXCEPT
                              !.included = Header(proof.tip.height,proof.tip.el,c.included.pin)],
                           book |-> BHistory!AfterLanding(proof.tip),
                           tx |-> IF branch = 1 THEN receipt ELSE 3-receipt,
                           spent |-> common.spent+1, used |-> common.used+1]
    /\ ForkRead(3,0)

SelectB ==
    /\ head = 1 /\ Len(forkRows) = 3 /\ head' = 2
    /\ c' = sibling.cut /\ inbox' = sibling.book
    /\ receipt' = sibling.tx /\ paid' = sibling.spent /\ nonce' = sibling.used
    /\ held' = IF nonce' = common.used THEN limbo ELSE 0
    /\ UNCHANGED <<cfg,p,chain,f,view,s,jobs,boot,w,history,prefix,rounds,route,phase,
                   proof,quotes,covered,sends,pool,finalTag,peerPool,polled,observed,
                   depth,prepared,blocks,tried,rejected,samples,common,archived,sibling,limbo>>
    /\ ForkRead(4,0)

\* An explicit offer with the sidecar is a separate action. No assumption
\* about automatic rebroadcast by a lander or any other node.
Reoffer ==
    /\ head = 2 /\ Len(forkRows) = 4 /\ branch = 0
    /\ held' = archived.tx
    /\ UNCHANGED <<retryVars,depth,prepared,blocks,tried,rejected,samples,
                   head,common,archived,sibling,limbo>>
    /\ ForkRead(5,IF held = archived.tx THEN 2 ELSE 1)

ReorgNext ==
    /\ UNCHANGED branch
    /\ ImportA \/ ExecuteB \/ SelectB \/ Reoffer
    /\ Exporting \/ \E log \in Logs :
          Len(forkRows') <= Len(log) /\ forkRows' = SubSeq(log,1,Len(forkRows'))

ExpectedFork(e) ==
    LET a == IF route = 2 THEN 1 ELSE 2
        b == CASE branch = 0 -> 0 [] branch = 1 -> a [] OTHER -> 3-a
        active == IF e = 1 THEN 0 ELSE IF e < 4 THEN 1 ELSE 2
        seen == <<0,a,b>>[active+1]
        charged == IF seen = 0 THEN 0 ELSE 1
        queued == CASE e = 1 -> IF route = 3 THEN 1 ELSE 2
                    [] e = 4 /\ branch = 0 /\ route = 4 -> a
                    [] e = 5 -> a [] OTHER -> 0
        result == IF e < 5 THEN 0 ELSE IF route = 4 THEN 2 ELSE 1
    IN ReorgInput \o <<e,active,queued,seen,charged*active,charged,
                       IF queued = 0 THEN charged ELSE 1,charged,IF seen = 0 THEN prefix ELSE 4,
                       IF e = 1 THEN 0 ELSE a,IF e < 3 THEN 0 ELSE b,result>>
ReorgDone == head = 2 /\ (branch # 0 \/ Len(forkRows) = 5)
ReorgOrder ==
    /\ head # 2 => PeerImportOrder
    /\ c.final = ParentCut /\ finalTag = 40
    /\ \A i \in DOMAIN forkRows : forkRows[i] = ExpectedFork(i)
    /\ head = 2 =>
        /\ SnapshotAtHead = sibling /\ archived.cut.included.height = 44
        /\ IF branch = 0 THEN SnapshotAtHead = common
           ELSE c = archived.cut /\ inbox = archived.book
ReorgSpec == ReorgInit /\ [][ReorgNext]_forkVars /\ WF_forkVars(ReorgNext)
ReorgProgress ==
    /\ AHistory!Order /\ BHistory!Order /\ [][CheckpointOrder]_vars
    /\ ((Exporting /\ phase = "fill") ~> ReorgDone)
ReorgReport ==
    IF ReorgDone /\ (Exporting \/ forkRows \in Logs)
    THEN PrintT("ETNA " \o ToString(forkRows)) ELSE TRUE
============================================================================
