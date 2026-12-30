--------------------------- MODULE ResubmitTrace ---------------------------
EXTENDS PressureSteps
VARIABLES prefix, rounds, route, phase, proof, quotes, covered, sends, pool,
          nonce, receipt, paid, finalTag, peerPool, polled, observed
retryVars == <<vars,history,prefix,rounds,route,phase,proof,quotes,covered,sends,
               pool,nonce,receipt,paid,finalTag,peerPool,polled,observed>>

\* One call to the transaction manager remains live. A second submission
\* is a different transaction with the same publication and sender nonce.
\* 0 keeps the original, 1 evicts it. With two pools the miner picks
\* the first pool (2), the second pool (3), or the first after relay (4).
TwoPools == route \in 2..4
Input == <<prefix,rounds,route>>
StartRetry ==
    /\ WindowInit([ProofWindow EXCEPT !.limit = 4])
    /\ prefix \in {0,2} /\ rounds \in 0..2 /\ route \in 0..4
    /\ phase = "fill" /\ proof = <<>> /\ quotes = 0 /\ covered = 0
    /\ sends = 0 /\ pool = 0 /\ nonce = 0 /\ receipt = 0 /\ paid = 0
    /\ finalTag = Frontier /\ peerPool = 0 /\ polled = {} /\ observed = <<>>

RetryInit ==
    /\ StartRetry
    /\ Exporting \/ \E log \in Logs : Input = SubSeq(log[1],1,3)

RecordMask(h) ==
    (IF 42 \in DOMAIN inbox.records /\ h >= 42 THEN 2 ELSE 0)
    + (IF 44 \in DOMAIN inbox.records /\ h >= 44 THEN 8 ELSE 0)
Preview == IF pool = 0 THEN Frontier ELSE proof.tip.height
\* The other node stops at the common parent with its transaction pending.
PeerPreview == IF ~TwoPools THEN 40 ELSE IF peerPool = 0 THEN Frontier ELSE proof.tip.height
ReadMask == (IF 1 \in polled THEN 1 ELSE 0) + (IF 2 \in polled THEN 2 ELSE 0)
Sample(event, snapshot, result) ==
    observed' = Append(observed, Input \o
        <<event,quotes',covered',sends',pool',nonce',receipt',paid',
          Frontier'-40,Preview'-40,finalTag'-40,RecordMask(Frontier)',RecordMask(finalTag)',
          snapshot,result,peerPool',PeerPreview'-40,IF event = 10 THEN ReadMask' ELSE 0>>)

Fill ==
    /\ phase = "fill" /\ PressureStep /\ Frontier' = Frontier
    /\ phase' = IF Applied' = 44 THEN "hold" ELSE "fill"
    /\ UNCHANGED <<proof,quotes,covered,sends,pool,nonce,receipt,paid,finalTag,peerPool,polled,observed>>

Hold ==
    /\ phase = "hold" /\ proof' = Packet(Frontier,44)
    /\ phase' = IF prefix = 2 THEN "prefix" ELSE "submit"
    /\ UNCHANGED <<vars,history,quotes,covered,sends,pool,nonce,receipt,paid,finalTag,peerPool,polled>>
    /\ Sample(1,1,0)

LandPrefix ==
    /\ phase = "prefix"
    /\ LET tx == Packet(Frontier,42)
       IN /\ VerdictAtL1(tx,tx,TRUE) = "ok" /\ SettleAtPin(tx.tip,102)
    /\ phase' = "submit"
    /\ UNCHANGED <<cfg,p,chain,f,view,s,jobs,boot,w,history,proof,quotes,covered,
                   sends,pool,nonce,receipt,paid,finalTag,peerPool,polled,observed>>

\* Estimate against the active RPC endpoint. Only its pool affects the pending block.
\* A fee tick can produce an estimate without a second broadcast.
Estimate ==
    IF pool = 0 THEN VerdictAtL1(proof,proof,TRUE)
    ELSE VerdictFor(proof,proof,TRUE,Preview,AfterLanding(proof.tip))
AfterEstimate(n) ==
    IF n < rounds THEN "tick" ELSE IF route = 0 THEN "mine" ELSE "retry"
Quote ==
    /\ phase \in {"submit","tick","renew"}
    /\ quotes' = quotes + 1
    /\ UNCHANGED <<vars,history,proof,nonce,receipt,paid,finalTag,peerPool,polled>>
    /\ IF Estimate = "settled"
       THEN /\ covered' = covered + 1 /\ UNCHANGED <<sends,pool>>
            /\ phase' = AfterEstimate(covered')
            /\ Sample(3,0,0)
       ELSE /\ Estimate = "ok" /\ UNCHANGED covered
            /\ sends' = sends + 1 /\ pool' = sends'
            /\ phase' = IF sends = 0 THEN AfterEstimate(0)
                        ELSE IF TwoPools THEN "select" ELSE "mine"
            /\ IF sends = 0 THEN Sample(2,1,0) ELSE Sample(5,0,0)

OpenRetry ==
    /\ phase = "retry" /\ pool = 1 /\ peerPool = 0
    /\ pool' = 0 /\ phase' = "renew"
    /\ peerPool' = IF TwoPools THEN pool ELSE 0
    /\ UNCHANGED <<vars,history,proof,quotes,covered,sends,nonce,receipt,paid,finalTag,polled>>
    /\ Sample(4,0,0)

\* At this point the active pool has the retry and the other still has
\* the original. Only the selected pool will produce the next L1 block.
SelectPool ==
    /\ phase = "select" /\ pool = 2 /\ peerPool = 1
    /\ CASE route = 2 -> pool' = peerPool /\ peerPool' = pool
         [] route = 3 -> UNCHANGED <<pool,peerPool>>
         [] route = 4 -> pool' = pool /\ peerPool' = pool
    /\ phase' = "watch"
    /\ UNCHANGED <<vars,history,proof,quotes,covered,sends,nonce,receipt,paid,finalTag,polled,observed>>

\* The fixture holds the miner to observe both receipt requests on the
\* selected endpoint. Either request can come first, without a receipt.
ReadReceipt(version) ==
    /\ phase = "watch" /\ version \notin polled
    /\ polled' = polled \cup {version}
    /\ UNCHANGED <<vars,history,phase,proof,quotes,covered,sends,pool,peerPool,
                   nonce,receipt,paid,finalTag,observed>>

ReleaseMiner ==
    /\ phase = "watch" /\ polled = {1,2} /\ phase' = "mine"
    /\ UNCHANGED <<vars,history,proof,quotes,covered,sends,pool,peerPool,nonce,receipt,paid,finalTag,polled>>
    /\ Sample(10,0,0)

Mine ==
    /\ phase = "mine" /\ pool # 0 /\ VerdictAtL1(proof,proof,TRUE) = "ok"
    /\ SettleAtPin(proof.tip,IF prefix = 0 THEN 102 ELSE 103)
    /\ nonce' = nonce + 1 /\ paid' = paid + 1 /\ receipt' = pool /\ pool' = 0
    /\ phase' = "idle"
    /\ UNCHANGED <<cfg,p,chain,f,view,s,jobs,boot,w,history,proof,quotes,covered,sends,finalTag,peerPool,polled>>
    /\ Sample(6,0,3)

Idle ==
    /\ phase = "idle" /\ Frontier = Applied /\ phase' = "lag"
    /\ UNCHANGED <<vars,history,proof,quotes,covered,sends,pool,nonce,receipt,paid,finalTag,peerPool,polled>>
    /\ Sample(7,2,1)

AdvanceTag ==
    /\ phase \in {"lag","final"}
    /\ UNCHANGED <<cfg,p,chain,f,view,s,inbox,jobs,boot,w,history,proof,quotes,covered,
                   sends,pool,nonce,receipt,paid,peerPool,polled>>
    /\ IF phase = "lag"
       THEN /\ finalTag' = inbox.records[Frontier].parent /\ UNCHANGED c
            /\ phase' = "final" /\ Sample(8,0,0)
       ELSE /\ finalTag' = Frontier /\ FinalizeLanding
            /\ phase' = "done" /\ Sample(9,0,0)

RetryAction ==
    /\ UNCHANGED <<prefix,rounds,route>>
    /\ Fill \/ Hold \/ LandPrefix \/ Quote \/ OpenRetry \/ SelectPool
       \/ (\E version \in {1,2} : ReadReceipt(version)) \/ ReleaseMiner
       \/ Mine \/ Idle \/ AdvanceTag
RetryNext ==
    /\ RetryAction
    /\ Exporting \/ \E log \in Logs :
         Len(observed') <= Len(log) /\ observed' = SubSeq(log,1,Len(observed'))

\* Reconstruct the observations independently of the transition variables.
\* Event 10 sits between the second broadcast and the first mined receipt.
Events == <<1,2>> \o [i \in 1..rounds |-> 3]
          \o (CASE route = 0 -> <<>> [] route = 1 -> <<4,5>> [] OTHER -> <<4,5,10>>)
          \o <<6,7,8,9>>
ExpectedSample(i) ==
    LET e == Events[i]
        used == IF e \in 6..9 THEN 1 ELSE 0
        winner == IF route \in {0,2} THEN 1 ELSE 2
        attempts == IF e < 2 THEN 0 ELSE IF e < 5 \/ route = 0 THEN 1 ELSE 2
        refused == IF e < 3 THEN 0 ELSE IF e = 3 THEN i-2 ELSE rounds
        queued == CASE e \in 2..3 -> 1 [] e = 5 -> 2 [] e = 10 -> winner [] OTHER -> 0
        other == CASE route < 2 \/ e < 4 -> 0 [] e < 6 \/ route = 3 -> 1 [] OTHER -> 2
        otherTip == IF route < 2 \/ e = 1 THEN 0 ELSE IF e < 4 THEN prefix ELSE 4
        tip == CASE e = 1 -> 0 [] used = 0 -> prefix [] OTHER -> 4
        final == CASE e = 9 -> 4 [] e = 8 -> prefix [] OTHER -> 0
        records == IF e = 1 THEN 0 ELSE prefix + 8*used
        reads == CASE e \in 1..2 -> 1 [] e = 7 -> 2 [] OTHER -> 0
        result == CASE e = 6 -> 3 [] e = 7 -> 1 [] OTHER -> 0
    IN Input \o <<e,attempts+refused,refused,attempts,queued,used,used*winner,used,
                  tip,IF queued = 0 THEN tip ELSE 4,final,records,
                  IF final = 4 THEN records ELSE final,reads,result,other,otherTip,
                  IF e = 10 THEN 3 ELSE 0>>

ResubmitOrder ==
    /\ SwitchOrigin /\ Len(observed) <= Len(Events)
    /\ \A i \in DOMAIN observed : observed[i] = ExpectedSample(i)
    /\ proof # <<>> => proof = Packet(40,44)
    /\ phase = "done" =>
         /\ c.final = c.included /\ Frontier = 44 /\ Len(observed) = Len(Events)
         /\ inbox.records[44].parent = 40+prefix /\ nonce = 1 /\ paid = 1

ResubmitSpec == RetryInit /\ [][RetryNext]_retryVars /\ WF_retryVars(RetryNext)
ResubmitProgress == Order /\ [][CheckpointOrder]_vars /\ ((Exporting /\ phase = "fill") ~> (phase = "done"))
Report ==
    IF phase = "done" /\ (Exporting \/ observed \in Logs)
    THEN PrintT("ETNA " \o ToString(observed)) ELSE TRUE
============================================================================
