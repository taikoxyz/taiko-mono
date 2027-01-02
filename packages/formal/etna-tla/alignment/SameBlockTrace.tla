-------------------------- MODULE SameBlockTrace --------------------------
EXTENDS PressureSteps
VARIABLES prefix, timing, quote, shortGas, phase, bids, pool, consumed, receipts, first, blocks, observed
blockVars == <<vars,history,prefix,timing,quote,shortGas,phase,bids,pool,consumed,
               receipts,first,blocks,observed>>

\* Account 1 holds the full batch. Account 2 may have the same proof
\* or its own prefix. With timing 2 the local sender waits until the
\* rival is pending before asking for its first estimate.
\* A pin names one L1 view. A separate retry uses a later pin.
BlockPin == 102
rivalFirst == IF timing = 0 THEN 0 ELSE 1
Declined == timing = 2 /\ prefix = 2
BlockInit ==
    /\ WindowInit(ProofWindow)
    /\ prefix \in 1..2 /\ timing \in 0..2 /\ quote = 0
    /\ shortGas \in IF prefix = 1 /\ timing = 1 THEN BOOLEAN ELSE {FALSE}
    /\ phase = "fill" /\ bids = <<>> /\ pool = <<0,0>> /\ consumed = <<0,0>>
    /\ receipts = <<0,0>> /\ first = 0 /\ blocks = 0 /\ observed = <<>>

\* The test miner also simulates the pending pool. It can show a
\* checkpoint before either receipt. Only the estimate sees the pending state.
Simulated ==
    CASE pool = <<1,1>> -> IF shortGas THEN 1 ELSE 2
      [] pool[1] = 1 -> 2
      [] pool[2] = 1 -> prefix
      [] OTHER -> Frontier-40

Sample(event, result) ==
    LET link == inbox'.records[Frontier'].parent
    IN observed' = Append(observed,
        <<prefix,timing,event,pool'[1],pool'[2],consumed'[1],consumed'[2],
          first',receipts'[1],receipts'[2],result,Frontier'-40,c'.final.height-40,
          link-40,Applied'-40,Committed'.height-40,
          IF Within(Applied'+1, Committed') THEN 0 ELSE 1,blocks',Simulated',quote'>>)

Advance ==
    /\ phase \in {"fill","prefix","drain"} /\ PressureStep /\ Frontier' = Frontier
    /\ UNCHANGED <<bids,pool,consumed,receipts,first,blocks>>
    /\ CASE phase = "fill" /\ Applied' = 42 -> phase' = "estimate" /\ UNCHANGED observed
         [] phase = "prefix" /\ Applied' = 43 -> phase' = "retry" /\ Sample(5,0)
         [] phase = "drain" /\ Applied' = 44 -> phase' = "done" /\ Sample(7,0)
         [] OTHER -> UNCHANGED <<phase,observed>>

PrepareBids ==
    /\ phase = "estimate" /\ bids' = <<Packet(40,42), Packet(40,40+prefix)>>
    /\ quote' = IF timing = 2 THEN 0 ELSE 1
    /\ \A i \in DOMAIN bids' : VerdictAtL1(bids'[i],bids'[i],TRUE) = "ok"
    /\ UNCHANGED <<vars,history,pool,consumed,receipts,first,blocks>>
    /\ phase' = "empty" /\ Sample(1,0)

EnqueueBid ==
    /\ phase \in {"empty","one"}
    /\ LET who == IF phase = "empty" THEN 1+rivalFirst ELSE 2-rivalFirst
       IN pool' = [pool EXCEPT ![who] = @+1]
    /\ UNCHANGED <<vars,history,bids,consumed,receipts,first,blocks>>
    /\ IF phase = "empty"
       THEN /\ phase' = IF timing = 2 THEN "estimateLocal" ELSE "one"
            /\ Sample(2,0)
       ELSE /\ phase' = "mine" /\ Sample(3,0)

\* Check the real batch against the state the rival would leave behind.
\* Neither a successful estimate nor a refusal consumes a nonce.
EstimateLocal ==
    /\ phase = "estimateLocal" /\ pool = <<0,1>>
    /\ UNCHANGED <<vars,history,bids,pool,consumed,receipts,first,blocks>>
    /\ LET rival == bids[2].tip
           verdict == VerdictFor(bids[1],bids[1],TRUE,rival.height,AfterLanding(rival))
       IN \/ /\ verdict = "settled" /\ quote' = 2
             /\ phase' = "mine" /\ Sample(8,4)
          \/ /\ verdict = "ok" /\ quote' = 1
             /\ phase' = "one" /\ Sample(8,0)

\* The only transition out of "inside" executes the second transaction.
\* No sample, recheck, finality or application step sees a partial L1 block.
Receipt(who, status) ==
    /\ pool[who] = 1
    /\ pool' = [pool EXCEPT ![who] = 0]
    /\ consumed' = [consumed EXCEPT ![who] = @+1]
    /\ receipts' = [receipts EXCEPT ![who] = status]
    /\ UNCHANGED <<cfg,p,chain,f,view,s,jobs,boot,w,history,bids>>

MineFirst ==
    /\ phase = "mine" /\ first' = 1+rivalFirst
    /\ LET tx == bids[first'] IN
         /\ VerdictAtL1(tx,tx,TRUE) = "ok" /\ SettleAtPin(tx.tip, BlockPin)
         /\ Receipt(first',1)
    /\ blocks' = blocks+1 /\ UNCHANGED observed
    /\ phase' = IF quote = 2 THEN "recheck" ELSE "inside"

\* The local estimate was refused. The next step follows the mined
\* rival and retires the job without ever broadcasting a transaction.
Recheck ==
    /\ phase = "recheck" /\ Frontier >= bids[1].tip.height
    /\ UNCHANGED <<vars,history,bids,pool,consumed,receipts,first,blocks>>
    /\ phase' = "drain" /\ Sample(4,2)

MineSecond ==
    /\ phase = "inside" /\ UNCHANGED <<first,blocks>>
    /\ LET who == 3-first
           tx == bids[who]
           verdict == VerdictAtL1(tx,tx,TRUE)
       IN \/ /\ verdict = "settled" /\ UNCHANGED <<inbox,c>> /\ Receipt(who,2)
             /\ phase' = "drain" /\ Sample(4, IF who = 1 THEN 2 ELSE 1)
          \/ /\ verdict = "ok" /\ ~shortGas /\ SettleAtPin(tx.tip, BlockPin) /\ Receipt(who,1)
             /\ phase' = "drain" /\ Sample(4,1)
          \/ /\ verdict = "ok" /\ shortGas /\ UNCHANGED <<inbox,c>> /\ Receipt(who,3)
             /\ phase' = "prefix" /\ Sample(4,3)

\* Only the local batch still covering the live frontier can retry.
\* The first two receipt statuses stay visible after the new transaction.
Retry ==
    /\ phase = "retry" /\ receipts[1] = 3
    /\ VerdictAtL1(bids[1],bids[1],TRUE) = "ok" /\ SettleAtPin(bids[1].tip, BlockPin+1)
    /\ consumed' = [consumed EXCEPT ![1] = @+1]
    /\ UNCHANGED <<cfg,p,chain,f,view,s,jobs,boot,w,history,bids,pool,receipts,first,blocks>>
    /\ phase' = "drain" /\ Sample(6,1)

BlockNext ==
    /\ UNCHANGED <<prefix,timing,shortGas>>
    /\ PrepareBids \/ EstimateLocal
       \/ /\ UNCHANGED quote
          /\ Advance \/ EnqueueBid \/ MineFirst \/ MineSecond \/ Recheck \/ Retry
    /\ Exporting \/ \E log \in Logs :
         Len(observed') <= Len(log) /\ observed' = SubSeq(log,1,Len(observed'))

Events == <<1,2>> \o (IF timing = 2 THEN <<8>> ELSE <<>>)
                  \o (IF Declined THEN <<>> ELSE <<3>>) \o <<4>>
                  \o (IF shortGas THEN <<5,6>> ELSE <<>>) \o <<7>>
BlockOrder ==
    /\ SwitchOrigin
    /\ first # 0 =>
         c.included.pin = IF consumed[1] = 2 THEN BlockPin+1 ELSE BlockPin
    /\ bids # <<>> => bids = <<Packet(40,42), Packet(40,40+prefix)>>
    /\ phase = "inside" =>
         /\ Frontier = 40 + (IF rivalFirst = 1 THEN prefix ELSE 2)
         /\ c.final.height = 40 /\ Applied = 42 /\ Len(observed) = (IF timing = 2 THEN 4 ELSE 3)
    /\ Frontier = 42 =>
         /\ inbox.records[42].leaf = Cut(42)
         /\ inbox.records[42].parent = (IF prefix = 1 /\ rivalFirst = 1 THEN 41 ELSE 40)
    /\ 41 \in DOMAIN inbox.records =>
         /\ inbox.records[41].parent = 40 /\ inbox.records[41].leaf = bids[1].leaves[1]
    /\ phase = "done" => Len(observed) = Len(Events) /\ Applied = 44 /\ Committed = c.final
    /\ Len(observed) <= Len(Events)
    /\ \A i \in DOMAIN observed :
       LET row == observed[i]
           event == Events[i]
           mined == event \in 4..7
           retried == shortGas /\ event >= 6
           partial == shortGas /\ event \in {4,5}
           cut == rivalFirst = 1 /\ prefix = 1
           local == CASE Declined -> 0 [] rivalFirst = 0 -> 1
                      [] prefix = 2 -> 2 [] shortGas -> 3 [] OTHER -> 1
       IN /\ SubSeq(row,1,3) = <<prefix,timing,event>>
          /\ SubSeq(row,4,5) = CASE event \in {2,8} -> <<1-rivalFirst,rivalFirst>>
                                  [] event = 3 -> <<1,1>> [] OTHER -> <<0,0>>
          /\ SubSeq(row,6,7) = CASE retried -> <<2,1>>
                                  [] mined /\ Declined -> <<0,1>>
                                  [] mined -> <<1,1>> [] OTHER -> <<0,0>>
          /\ SubSeq(row,8,10) = IF mined THEN <<1+rivalFirst,local,2-rivalFirst>> ELSE <<0,0,0>>
          /\ row[11] = CASE event = 8 /\ Declined -> 4 [] event = 4 /\ Declined -> 2
                         [] event = 4 -> local [] event = 6 -> 1 [] OTHER -> 0
          /\ row[12] = CASE partial -> 1 [] mined -> 2 [] OTHER -> 0
          /\ row[13] = CASE event = 7 -> 2 [] event \in {5,6} -> 1 [] OTHER -> 0
          /\ row[14] = (IF cut /\ row[12] = 2 THEN 1 ELSE 0)
          /\ row[15] = 2+row[13] /\ row[16] = row[13] /\ row[17] = 1
          /\ row[18] = (IF mined THEN 1 ELSE 0)
          /\ row[19] = CASE event \in {2,8} /\ rivalFirst = 1 -> prefix
                         [] event = 2 -> 2
                         [] event = 3 -> IF shortGas THEN 1 ELSE 2
                         [] OTHER -> row[12]
          /\ row[20] = CASE timing = 2 /\ event \in {1,2} -> 0
                         [] Declined -> 2 [] OTHER -> 1

BlockSpec == BlockInit /\ [][BlockNext]_blockVars /\ WF_blockVars(BlockNext)
BlockProgress == (Exporting /\ phase = "empty") ~> (phase = "done")
Report ==
    IF phase = "done" /\ (Exporting \/ observed \in Logs)
    THEN PrintT("ETNA " \o ToString(observed))
    ELSE TRUE
=============================================================================
