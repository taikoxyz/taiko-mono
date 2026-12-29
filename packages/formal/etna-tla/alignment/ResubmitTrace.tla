--------------------------- MODULE ResubmitTrace ---------------------------
EXTENDS PressureSteps
VARIABLES prefix, rounds, evict, phase, proof, quotes, covered, sends, pool,
          nonce, receipt, paid, finalTag, observed
retryVars == <<vars,history,prefix,rounds,evict,phase,proof,quotes,covered,sends,
               pool,nonce,receipt,paid,finalTag,observed>>

\* One call to the transaction manager remains live. A second submission
\* is a different transaction with the same publication and sender nonce.
Input == <<prefix,rounds,evict>>
RetryInit ==
    /\ WindowInit([ProofWindow EXCEPT !.limit = 4])
    /\ prefix \in {0,2} /\ rounds \in 0..2 /\ evict \in 0..1
    /\ Exporting \/ \E log \in Logs : Input = SubSeq(log[1],1,3)
    /\ phase = "fill" /\ proof = <<>> /\ quotes = 0 /\ covered = 0
    /\ sends = 0 /\ pool = 0 /\ nonce = 0 /\ receipt = 0 /\ paid = 0
    /\ finalTag = Frontier /\ observed = <<>>

RecordMask(h) ==
    (IF 42 \in DOMAIN inbox.records /\ h >= 42 THEN 2 ELSE 0)
    + (IF 44 \in DOMAIN inbox.records /\ h >= 44 THEN 8 ELSE 0)
Preview == IF pool = 0 THEN Frontier ELSE proof.tip.height
Sample(event, snapshot, result) ==
    observed' = Append(observed, Input \o
        <<event,quotes',covered',sends',pool',nonce',receipt',paid',
          Frontier'-40,Preview'-40,finalTag'-40,RecordMask(Frontier)',RecordMask(finalTag)',
          snapshot,result>>)

Fill ==
    /\ phase = "fill" /\ PressureStep /\ Frontier' = Frontier
    /\ phase' = IF Applied' = 44 THEN "hold" ELSE "fill"
    /\ UNCHANGED <<proof,quotes,covered,sends,pool,nonce,receipt,paid,finalTag,observed>>

Hold ==
    /\ phase = "hold" /\ proof' = Packet(Frontier,44)
    /\ phase' = IF prefix = 2 THEN "prefix" ELSE "submit"
    /\ UNCHANGED <<vars,history,quotes,covered,sends,pool,nonce,receipt,paid,finalTag>>
    /\ Sample(1,1,0)

LandPrefix ==
    /\ phase = "prefix"
    /\ LET tx == Packet(Frontier,42)
       IN /\ VerdictAtL1(tx,tx,TRUE) = "ok" /\ SettleAtPin(tx.tip,102)
    /\ phase' = "submit"
    /\ UNCHANGED <<cfg,p,chain,f,view,s,jobs,boot,w,history,proof,quotes,covered,
                   sends,pool,nonce,receipt,paid,finalTag,observed>>

\* The pending block includes the original unless the local miner evicts it.
\* A fee tick can produce an estimate without a second broadcast.
Estimate ==
    IF pool = 0 THEN VerdictAtL1(proof,proof,TRUE)
    ELSE VerdictFor(proof,proof,TRUE,Preview,AfterLanding(proof.tip))
AfterEstimate(n) ==
    IF n < rounds THEN "tick" ELSE IF evict = 1 THEN "evict" ELSE "mine"
Quote ==
    /\ phase \in {"submit","tick","renew"}
    /\ quotes' = quotes + 1
    /\ UNCHANGED <<vars,history,proof,nonce,receipt,paid,finalTag>>
    /\ IF Estimate = "settled"
       THEN /\ covered' = covered + 1 /\ UNCHANGED <<sends,pool>>
            /\ phase' = AfterEstimate(covered')
            /\ Sample(3,0,0)
       ELSE /\ Estimate = "ok" /\ UNCHANGED covered
            /\ sends' = sends + 1 /\ pool' = sends'
            /\ phase' = IF sends = 0 THEN AfterEstimate(0) ELSE "mine"
            /\ IF sends = 0 THEN Sample(2,1,0) ELSE Sample(5,0,0)

Evict ==
    /\ phase = "evict" /\ pool = 1 /\ pool' = 0 /\ phase' = "renew"
    /\ UNCHANGED <<vars,history,proof,quotes,covered,sends,nonce,receipt,paid,finalTag>>
    /\ Sample(4,0,0)

Mine ==
    /\ phase = "mine" /\ pool # 0 /\ VerdictAtL1(proof,proof,TRUE) = "ok"
    /\ SettleAtPin(proof.tip,IF prefix = 0 THEN 102 ELSE 103)
    /\ nonce' = nonce + 1 /\ paid' = paid + 1 /\ receipt' = pool /\ pool' = 0
    /\ phase' = "idle"
    /\ UNCHANGED <<cfg,p,chain,f,view,s,jobs,boot,w,history,proof,quotes,covered,sends,finalTag>>
    /\ Sample(6,0,3)

Idle ==
    /\ phase = "idle" /\ Frontier = Applied /\ phase' = "lag"
    /\ UNCHANGED <<vars,history,proof,quotes,covered,sends,pool,nonce,receipt,paid,finalTag>>
    /\ Sample(7,2,1)

AdvanceTag ==
    /\ phase \in {"lag","final"}
    /\ UNCHANGED <<cfg,p,chain,f,view,s,inbox,jobs,boot,w,history,proof,quotes,covered,
                   sends,pool,nonce,receipt,paid>>
    /\ IF phase = "lag"
       THEN /\ finalTag' = inbox.records[Frontier].parent /\ UNCHANGED c
            /\ phase' = "final" /\ Sample(8,0,0)
       ELSE /\ finalTag' = Frontier /\ FinalizeLanding
            /\ phase' = "done" /\ Sample(9,0,0)

RetryNext ==
    /\ UNCHANGED <<prefix,rounds,evict>>
    /\ Fill \/ Hold \/ LandPrefix \/ Quote \/ Evict \/ Mine \/ Idle \/ AdvanceTag
    /\ Exporting \/ \E log \in Logs :
         Len(observed') <= Len(log) /\ observed' = SubSeq(log,1,Len(observed'))

\* Reconstruct each expected row from the schedule alone. In particular
\* the empty pool after eviction does not undo a send or consume a nonce.
Events == <<1,2>> \o [i \in 1..rounds |-> 3]
          \o (IF evict = 1 THEN <<4,5>> ELSE <<>>) \o <<6,7,8,9>>
ExpectedSample(i) ==
    LET e == Events[i]
        used == IF e >= 6 THEN 1 ELSE 0
        attempts == IF e < 2 THEN 0 ELSE IF e < 5 THEN 1 ELSE 1+evict
        refused == IF e < 3 THEN 0 ELSE IF e = 3 THEN i-2 ELSE rounds
        queued == CASE e \in 2..3 -> 1 [] e = 5 -> 2 [] OTHER -> 0
        tip == CASE e = 1 -> 0 [] e < 6 -> prefix [] OTHER -> 4
        final == CASE e = 9 -> 4 [] e = 8 -> prefix [] OTHER -> 0
        records == IF e = 1 THEN 0 ELSE prefix + 8*used
        reads == CASE e \in 1..2 -> 1 [] e = 7 -> 2 [] OTHER -> 0
        result == CASE e = 6 -> 3 [] e = 7 -> 1 [] OTHER -> 0
    IN Input \o <<e,attempts+refused,refused,attempts,queued,used,used*(1+evict),used,
                  tip,IF queued = 0 THEN tip ELSE 4,final,records,
                  IF final = 4 THEN records ELSE final,reads,result>>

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
