-------------------------- MODULE ThreeLanderTrace --------------------------
EXTENDS PressureSteps
VARIABLES prefix, target, peerParent, timing, phase, bids, quote, pool, consumed,
          first, receipts, blocks, published, savedBlock, finalTag, observed
threeVars == <<vars,history,prefix,target,peerParent,timing,phase,bids,quote,pool,
               consumed,first,receipts,blocks,published,savedBlock,finalTag,observed>>

\* A third account lands the short prefix in the first L1 block. The
\* two competing accounts in the next block are local (1) and peer (2).
\* The peer can prepare against the original tip or the newly mined one.
Schedule == <<prefix,target,peerParent,timing>>
BlockView == [height |-> Frontier, entries |-> inbox.records, signals |-> published]

\* Retain the successive shared-model signal writes, including both
\* transactions in a shared block. A later write preserves earlier roots.
SaveSignal ==
    LET h == inbox'.signal.height
    IN published' = [i \in DOMAIN published \cup {h} |->
                       IF i = h THEN inbox'.signal ELSE published[i]]

ThreeInit ==
    /\ WindowInit([ProofWindow EXCEPT !.limit = 4])
    /\ prefix \in 1..2 /\ target \in 3..4 /\ peerParent \in {0,prefix}
    /\ timing \in IF target = 3 THEN 0..2 ELSE 0..3
    /\ Exporting \/ \E log \in Logs : Schedule = SubSeq(log[1],1,4)
    /\ phase = "fill" /\ bids = <<>> /\ quote = 0
    /\ pool = <<0,0>> /\ consumed = <<0,0>> /\ first = 0 /\ receipts = <<0,0>>
    /\ published = [i \in {Frontier} |-> inbox.signal]
    /\ blocks = 0 /\ savedBlock = BlockView /\ finalTag = BlockView /\ observed = <<>>

Bit(b) == IF b THEN 1 ELSE 0
Mask(entries) ==
    LET keys == DOMAIN entries
    IN Bit(41 \in keys) + 2*Bit(42 \in keys) + 4*Bit(43 \in keys) + 8*Bit(44 \in keys)
Link(h) == IF h \in DOMAIN inbox.records THEN inbox.records[h].parent-40 ELSE 0
PendingTip ==
    IF pool[1] = 1 THEN bids[1].tip.height
    ELSE IF pool[2] = 1 THEN bids[2].tip.height ELSE Frontier

\* The receipt encodes 0 for no transaction, 1 for paid AlreadySettled,
\* or 1+c for success with the actual (nonzero) checkpoint from Landed.
\* A snapshot reads the checkpoint and its record at one L1 pin.
\* The runner may query them before or after obtaining a local receipt.
Sample(event,outcome,snapshot) ==
    observed' = Append(observed, Schedule \o
        <<event,blocks',pool'[1],pool'[2],consumed'[1],consumed'[2],quote',first',
          receipts'[1],receipts'[2],outcome,Frontier'-40,PendingTip'-40,
          finalTag'.height-40,Mask(inbox'.records),Mask(finalTag'.entries),Link(43)',Link(44)',
          IF snapshot THEN 1+Bit(receipts'[1] # 0) ELSE 0,
          Mask(published'),Mask(finalTag'.signals)>>)

Fill ==
    /\ phase = "fill" /\ PressureStep /\ Frontier' = Frontier
    /\ phase' = IF Applied' = 44 THEN "hold" ELSE "fill"
    /\ UNCHANGED <<published,bids,quote,pool,consumed,first,receipts,blocks,savedBlock,finalTag,observed>>

Hold ==
    /\ phase = "hold"
    /\ UNCHANGED <<published,vars,history,quote,pool,consumed,first,receipts,blocks,savedBlock,finalTag>>
    /\ bids' = <<Packet(Frontier,44), IF peerParent = 0 THEN Packet(Frontier,40+target) ELSE <<>>>>
    /\ phase' = "prefix" /\ Sample(1,0,TRUE)

LandPrefix ==
    /\ phase = "prefix"
    /\ UNCHANGED <<cfg,p,chain,f,view,s,jobs,boot,w,history,bids,quote,pool,consumed,first,receipts,finalTag>>
    /\ LET tx == Packet(Frontier,40+prefix)
       IN /\ VerdictAtL1(tx,tx,TRUE) = "ok" /\ SettleAtPin(tx.tip,102) /\ SaveSignal
    /\ savedBlock' = BlockView' /\ blocks' = blocks+1
    /\ phase' = "prepare" /\ Sample(2,0,FALSE)

PreparePeer ==
    /\ phase = "prepare"
    /\ bids' = IF peerParent = 0 THEN bids ELSE [bids EXCEPT ![2] = Packet(Frontier,40+target)]
    /\ \A i \in 1..2 : VerdictAtL1(bids'[i],bids'[i],TRUE) = "ok"
    /\ quote' = Bit(timing < 2) /\ phase' = "queue"
    /\ UNCHANGED <<published,vars,history,pool,consumed,first,receipts,blocks,savedBlock,finalTag,observed>>

\* The isolated miner admits in FIFO order. With timing 3 the proof
\* remains held until the peer has mined the entire local publication.
QueueFirst ==
    /\ phase = "queue"
    /\ UNCHANGED <<published,vars,history,bids,quote,consumed,first,receipts,blocks,savedBlock,finalTag>>
    /\ pool' = IF timing = 0 THEN <<1,0>> ELSE <<0,1>>
    /\ phase' = (IF timing = 3 THEN "mine" ELSE "another") /\ Sample(3,0,quote = 1)

QueueAnother ==
    /\ phase = "another"
    /\ UNCHANGED <<published,vars,history,bids,consumed,first,receipts,blocks,savedBlock,finalTag>>
    /\ LET rival == bids[2].tip
           estimate == VerdictFor(bids[1],bids[1],TRUE,rival.height,AfterLanding(rival))
           refused == timing = 2 /\ estimate = "settled"
       IN /\ estimate \in {"ok","settled"}
          /\ quote' = IF refused THEN 2 ELSE 1
          /\ pool' = IF refused THEN pool ELSE <<1,1>>
          /\ phase' = "mine" /\ Sample(4,IF refused THEN 4 ELSE 0,timing = 2)

\* Execute both transactions at one pin. The included and finalized
\* observations never expose the first transaction alone in a shared block.
Execute(who) ==
    /\ pool[who] = 1
    /\ pool' = [pool EXCEPT ![who] = 0]
    /\ consumed' = [consumed EXCEPT ![who] = @+1]
    /\ LET tx == bids[who]
           verdict == VerdictAtL1(tx,tx,TRUE)
       IN \/ /\ verdict = "ok" /\ SettleAtPin(tx.tip,103) /\ SaveSignal
             /\ receipts' = [receipts EXCEPT ![who] = 1+(Frontier-40)]
          \/ /\ verdict = "settled" /\ UNCHANGED <<inbox,c,published>>
             /\ receipts' = [receipts EXCEPT ![who] = 1]
    /\ UNCHANGED <<cfg,p,chain,f,view,s,jobs,boot,w,history,bids,quote,savedBlock,finalTag>>

MineFirst ==
    /\ phase = "mine" /\ first' = IF timing = 0 THEN 1 ELSE 2
    /\ Execute(first') /\ blocks' = blocks+1
    /\ IF pool'[3-first'] = 1
       THEN /\ phase' = "inside" /\ UNCHANGED observed
       ELSE /\ Frontier' >= bids[1].tip.height
            /\ phase' = IF quote = 2 THEN "recheck" ELSE "idle"
            /\ Sample(5,IF quote = 2 THEN 0 ELSE 2,quote = 0)

MineSecond ==
    /\ phase = "inside" /\ Execute(3-first)
    /\ UNCHANGED <<first,blocks>>
    /\ phase' = "idle" /\ Sample(5,IF receipts'[1] = 1 THEN 2 ELSE 3,receipts'[1] = 1)

Poll ==
    /\ phase \in {"recheck","idle"} /\ Frontier = Applied
    /\ UNCHANGED <<published,vars,history,bids,quote,pool,consumed,first,receipts,blocks,savedBlock,finalTag>>
    /\ IF phase = "recheck"
       THEN /\ phase' = "idle" /\ Sample(6,2,TRUE)
       ELSE /\ phase' = "lag" /\ Sample(7,1,TRUE)

\* Two empty blocks advance Anvil's finalized tag. The first exposes
\* the prefix snapshot at the RPC, without an intervening validator poll.
AdvanceTag ==
    /\ phase \in {"lag","final"} /\ blocks' = blocks+1
    /\ UNCHANGED <<published,cfg,p,chain,f,view,s,inbox,jobs,boot,w,history,bids,quote,pool,
                   consumed,first,receipts,savedBlock>>
    /\ IF phase = "lag"
       THEN /\ finalTag' = savedBlock /\ UNCHANGED c
            /\ phase' = "final" /\ Sample(8,0,FALSE)
       ELSE /\ finalTag' = BlockView /\ FinalizeLanding
            /\ phase' = "done" /\ Sample(9,0,FALSE)

ThreeNext ==
    /\ UNCHANGED <<prefix,target,peerParent,timing>>
    /\ Fill \/ Hold \/ LandPrefix \/ PreparePeer \/ QueueFirst \/ QueueAnother
       \/ MineFirst \/ MineSecond \/ Poll \/ AdvanceTag
    /\ Exporting \/ \E log \in Logs :
         Len(observed') <= Len(log) /\ observed' = SubSeq(log,1,Len(observed'))

\* Independent oracle over public samples. In particular, a paid revert,
\* a declined estimate and a skipped send all end at exactly the same tip.
Declined == target = 4 /\ timing = 2
Sent == timing < 2 \/ (timing = 2 /\ target = 3)
ViaThree == target = 3 /\ timing # 0
Events == <<1,2,3>> \o (IF timing = 3 THEN <<>> ELSE <<4>>) \o <<5>> \o
          (IF Declined THEN <<6>> ELSE <<>>) \o <<7,8,9>>
ExpectedRow(i) ==
    LET row == observed[i]
        e == Events[i]
        mined == e >= 5
        final == CASE e = 9 -> 4 [] e = 8 -> prefix [] OTHER -> 0
        tip == IF mined THEN 4 ELSE IF e = 1 THEN 0 ELSE prefix
        next == CASE e = 3 /\ timing # 0 -> target [] e \in 3..4 -> 4 [] OTHER -> tip
        queued == CASE e = 3 -> IF timing = 0 THEN <<1,0>> ELSE <<0,1>>
                    [] e = 4 -> <<Bit(Sent),1>> [] OTHER -> <<0,0>>
        priced == CASE e < 3 \/ timing = 3 \/ (timing = 2 /\ e = 3) -> 0
                    [] Declined -> 2 [] OTHER -> 1
        result == CASE e = 4 /\ Declined -> 4
                    [] e = 5 /\ ~Declined -> IF timing = 0 \/ ViaThree THEN 3 ELSE 2
                    [] e = 6 -> 2 [] e = 7 -> 1 [] OTHER -> 0
        local == CASE ~Sent -> 0 [] timing = 0 -> 1+prefix [] ViaThree -> 4 [] OTHER -> 1
        peer == IF timing = 0 THEN 1 ELSE 1+prefix
        reread == e = 5 /\ timing = 1 /\ target = 4
        returned == e = (CASE timing = 3 -> 5 [] timing = 2 -> 4 [] OTHER -> 3)
        reads == CASE reread \/ (e = 7 /\ Sent) -> 2
                   [] e \in {1,6,7} \/ returned -> 1 [] OTHER -> 0
        complete == prefix + 8 + 4*Bit(ViaThree)
    IN /\ SubSeq(row,1,4) = Schedule /\ row[5] = e
       /\ row[6] = CASE e = 1 -> 0 [] e < 5 -> 1 [] e < 8 -> 2 [] OTHER -> e-5
       /\ SubSeq(row,7,8) = queued
       /\ SubSeq(row,9,10) = <<Bit(mined /\ Sent),Bit(mined)>>
       /\ row[11] = priced /\ row[12] = IF mined THEN 1+Bit(timing # 0) ELSE 0
       /\ SubSeq(row,13,14) = IF mined THEN <<local,peer>> ELSE <<0,0>>
       /\ SubSeq(row,15,18) = <<result,tip,next,final>>
       /\ row[19] = IF mined THEN complete ELSE tip
       /\ row[20] = IF e = 9 THEN complete ELSE final
       /\ row[21] = IF mined /\ ViaThree THEN prefix ELSE 0
       /\ row[22] = IF mined THEN (IF ViaThree THEN 3 ELSE prefix) ELSE 0
       /\ row[23] = reads /\ row[24] = row[19] /\ row[25] = row[20]

ThreeOrder ==
    /\ DOMAIN published = DOMAIN inbox.records
    /\ \A h \in DOMAIN published : published[h] = Signal(inbox.records[h].leaf)
    /\ SwitchOrigin /\ Len(observed) <= Len(Events)
    /\ \A i \in DOMAIN observed : ExpectedRow(i)
    /\ bids # <<>> => bids[1] = Packet(40,44)
    /\ bids # <<>> /\ bids[2] # <<>> => bids[2] = Packet(40+peerParent,40+target)
    /\ phase = "inside" => blocks = 2 /\ observed[Len(observed)][6] = 1
    /\ phase = "done" =>
         /\ Len(observed) = Len(Events) /\ pool = <<0,0>>
         /\ c.included = c.final /\ Frontier = 44 /\ finalTag = BlockView

ThreeSpec == ThreeInit /\ [][ThreeNext]_threeVars /\ WF_threeVars(ThreeNext)
ThreeProgress == Order /\ [][CheckpointOrder]_vars /\ ((Exporting /\ phase = "fill") ~> (phase = "done"))
Report ==
    IF phase = "done" /\ (Exporting \/ observed \in Logs)
    THEN PrintT("ETNA " \o ToString(observed)) ELSE TRUE
============================================================================
