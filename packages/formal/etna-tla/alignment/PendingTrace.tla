---------------------------- MODULE PendingTrace ----------------------------
EXTENDS PressureSteps
VARIABLES rounds, keep, phase, batch, held, proofs, attempts, covered, sends,
          pool, paid, receipts, observed
pendingVars == <<vars,history,rounds,keep,phase,batch,held,proofs,attempts,covered,
                 sends,pool,paid,receipts,observed>>

\* Two senders have the same full proof. Only one will have a receipt.
\* The test miner resolves the rival after one or two local estimates.
PendingInit ==
    /\ WindowInit(ProofWindow)
    /\ rounds \in 1..2 /\ keep \in 0..1 /\ phase = "fill"
    /\ batch = "none" /\ held = FALSE /\ proofs = 0
    /\ attempts = 0 /\ covered = 0 /\ sends = 0
    /\ pool = <<0,0>> /\ paid = <<0,0>> /\ receipts = <<0,0>>
    /\ observed = <<>>

\* The pool can affect estimates before either party spends a nonce.
Preview == IF pool = <<0,0>> THEN Frontier ELSE batch.tip.height
Sample(event, outcome) ==
    observed' = Append(observed,
        <<rounds,keep,event,attempts',covered',sends',pool'[1],pool'[2],
          paid'[1],paid'[2],Frontier'-40,c'.final.height-40,Preview'-40,
          Applied'-40,Committed'.height-40,receipts'[1],receipts'[2],outcome,proofs'>>)

Advance ==
    /\ phase \in {"fill","adopt"} /\ PressureStep /\ Frontier' = Frontier
    /\ UNCHANGED <<batch,held,proofs,attempts,covered,sends,pool,paid,receipts>>
    /\ IF phase = "fill" /\ Applied' = 42
       THEN /\ phase' = "prove" /\ UNCHANGED observed
       ELSE IF phase = "adopt" /\ Applied' = 44
            THEN /\ phase' = "done" /\ Sample(8,0)
            ELSE UNCHANGED <<phase,observed>>

PrepareBatch ==
    /\ phase = "prove" /\ batch' = Packet(Frontier,Applied)
    /\ held' = TRUE /\ proofs' = proofs+1
    /\ UNCHANGED <<vars,history,attempts,covered,sends,pool,paid,receipts>>
    /\ phase' = "ready" /\ Sample(1,0)

QueueRival ==
    /\ phase = "ready" /\ VerdictAtL1(batch,batch,TRUE) = "ok"
    /\ pool' = <<0,1>>
    /\ UNCHANGED <<vars,history,batch,held,proofs,attempts,covered,sends,paid,receipts>>
    /\ phase' = "estimate" /\ Sample(2,0)

\* A retry rechecks the mined checkpoint. The sender estimates against
\* the pending view. Only an accepted estimate releases a transaction.
TryLocal ==
    /\ phase = "estimate" /\ Frontier < batch.tip.height
    /\ attempts' = attempts+1 /\ proofs' = IF held THEN proofs ELSE proofs+1
    /\ UNCHANGED <<vars,history,batch,paid,receipts>>
    /\ LET ledger == IF pool[2] = 1 THEN AfterLanding(batch.tip) ELSE inbox
           result == VerdictFor(batch,batch,TRUE,Preview,ledger)
       IN \/ /\ result = "settled" /\ covered' = covered+1
             /\ held' = TRUE /\ UNCHANGED <<pool,sends>>
             /\ phase' = IF covered' = rounds THEN "resolve" ELSE "estimate"
             /\ Sample(3,4)
          \/ /\ result = "ok" /\ sends' = sends+1 /\ pool' = <<1,0>>
             /\ held' = TRUE /\ UNCHANGED covered
             /\ phase' = "local" /\ Sample(5,0)

DropRival ==
    /\ phase = "resolve" /\ keep = 0 /\ pool = <<0,1>>
    /\ pool' = <<0,0>>
    /\ UNCHANGED <<vars,history,batch,held,proofs,attempts,covered,sends,paid,receipts>>
    /\ phase' = "recheck" /\ Sample(4,0)

Mine(who) ==
    /\ pool[who] = 1 /\ VerdictAtL1(batch,batch,TRUE) = "ok"
    /\ SettleAtPin(batch.tip,102)
    /\ pool' = <<0,0>> /\ paid' = [paid EXCEPT ![who] = @+1]
    /\ receipts' = [receipts EXCEPT ![who] = @+1]
    /\ UNCHANGED <<cfg,p,chain,f,view,s,jobs,boot,w,history,batch,proofs,attempts,covered,sends>>

MineRival ==
    /\ phase = "resolve" /\ keep = 1 /\ Mine(2)
    /\ UNCHANGED held /\ phase' = "recheck" /\ Sample(4,0)

Reconcile ==
    /\ phase = "recheck"
    /\ UNCHANGED <<vars,history,batch,proofs,attempts,covered,sends,pool,paid,receipts>>
    /\ IF Frontier >= batch.tip.height
       THEN /\ held' = FALSE /\ phase' = "poll" /\ Sample(6,2)
       ELSE /\ UNCHANGED <<held,observed>> /\ phase' = "estimate"

MineLocal ==
    /\ phase = "local" /\ Mine(1)
    /\ held' = FALSE /\ phase' = "poll" /\ Sample(6,1)

\* The next step must wait. A retained job would be rebuilt again.
IdlePoll ==
    /\ phase = "poll" /\ Applied = Frontier
    /\ UNCHANGED <<vars,history,batch,proofs,attempts,covered,sends,pool,paid,receipts>>
    /\ held' = FALSE /\ phase' = "adopt" /\ Sample(7,IF held THEN 2 ELSE 3)

PendingNext ==
    /\ UNCHANGED <<rounds,keep>>
    /\ Advance \/ PrepareBatch \/ QueueRival \/ TryLocal \/ DropRival
       \/ MineRival \/ Reconcile \/ MineLocal \/ IdlePoll
    /\ Exporting \/ \E log \in Logs :
         Len(observed') <= Len(log) /\ observed' = SubSeq(log,1,Len(observed'))

Events == <<1,2,3>> \o (IF rounds = 2 THEN <<3>> ELSE <<>>) \o <<4>>
                    \o (IF keep = 0 THEN <<5>> ELSE <<>>) \o <<6,7,8>>
PendingOrder ==
    /\ SwitchOrigin
    /\ proofs > 0 => batch = Packet(40,42)
    /\ Frontier = 42 => inbox.records[42].parent = 40 /\ inbox.records[42].leaf = Cut(42)
    /\ phase = "done" => Len(observed) = Len(Events) /\ ~held /\ Committed = c.final
    /\ Len(observed) <= Len(Events)
    /\ \A i \in DOMAIN observed :
       LET row == observed[i]
           event == Events[i]
           refusals == CASE event < 3 -> 0 [] event = 3 -> i-2 [] OTHER -> rounds
           local == IF keep = 0 /\ event >= 5 THEN 1 ELSE 0
           mined == (keep = 1 /\ event >= 4) \/ event >= 6
           charged == IF mined THEN <<1-keep,keep>> ELSE <<0,0>>
       IN /\ SubSeq(row,1,3) = <<rounds,keep,event>>
          /\ SubSeq(row,4,6) = <<refusals+local,refusals,local>>
          /\ SubSeq(row,7,8) = CASE event \in {2,3} -> <<0,1>>
                                  [] event = 5 -> <<1,0>> [] OTHER -> <<0,0>>
          /\ SubSeq(row,9,10) = charged /\ SubSeq(row,16,17) = charged
          /\ row[11] = (IF mined THEN 2 ELSE 0)
          /\ row[12] = (IF event = 8 THEN 2 ELSE 0)
          /\ row[13] = (IF event \in {2,3,5} THEN 2 ELSE row[11])
          /\ row[14] = 2+row[12] /\ row[15] = row[12]
          /\ row[18] = CASE event = 3 -> 4 [] event = 6 -> 1+keep
                         [] event = 7 -> 3 [] OTHER -> 0
          /\ row[19] = 1

PendingSpec == PendingInit /\ [][PendingNext]_pendingVars /\ WF_pendingVars(PendingNext)
PendingProgress == (Exporting /\ phase = "ready") ~> (phase = "done")
Report ==
    IF phase = "done" /\ (Exporting \/ observed \in Logs)
    THEN PrintT("ETNA " \o ToString(observed))
    ELSE TRUE
=============================================================================
