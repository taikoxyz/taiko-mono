------------------------- MODULE OverlapTrustTrace --------------------------
EXTENDS PressureSteps
VARIABLES prefix, early, late, shortGas, phase, ticket, sent, rivals,
          online, replica, attempts, reverted, observed

\* Heights 40..44 map to 0..4. Three live validators share one application
\* history. The fourth retains a prefix while its app and Comet are down.
OverlapInit ==
    /\ WindowInit(ProofWindow)
    /\ prefix \in 1..2 /\ early \in 0..1 /\ late \in 0..2
    /\ Exporting => IF late = 2 THEN prefix = 1+early
                    ELSE ((prefix+early = 2) = (late = 0))
    \* After a prefix lands, checking its stored leaf can cost more gas.
    \* Let the implementation's first receipt settle this choice.
    /\ shortGas \in IF prefix = 1 /\ late = 2 THEN BOOLEAN ELSE {FALSE}
    /\ reverted = 0
    /\ phase = "fill" /\ ticket = "none" /\ sent = 0 /\ rivals = 0 /\ attempts = 0
    /\ online = TRUE /\ replica = Applied /\ observed = <<>>

Sample(event, outcome) ==
    LET record == inbox'.records[Frontier']
    IN observed' = Append(observed,
          <<prefix, early, late, event, Len(ticket'.payload), Frontier'-40,
            c'.final.height-40, record.parent-40,
            sent', rivals', Applied'-40, IF online' THEN 1 ELSE 0, replica'-40,
            IF online' THEN c'.matched.height-40 ELSE 0, attempts', outcome, reverted'>>)

AdvanceWindow ==
    /\ phase \in {"fill","prefix","drain"}
    /\ PressureStep /\ Frontier' = Frontier
    /\ phase = "prefix" => Applied < 43 /\ UNCHANGED c.final
    /\ phase' = IF phase = "fill" /\ Applied' = 42 THEN "hold" ELSE phase
    /\ replica' = IF online THEN Applied' ELSE replica
    /\ UNCHANGED <<ticket,sent,rivals,online,attempts,observed>>

Hold ==
    /\ phase = "hold" /\ ~Inherits /\ Matched
    /\ ticket' = Packet(Frontier,Applied)
    /\ phase' = IF late = 0 THEN "race" ELSE "check"
    /\ UNCHANGED <<vars,history,sent,rivals,online,replica,attempts>>
    /\ Sample(1,0)

\* Rival arrives before the post-proof check, before the estimate,
\* or after a successful estimate but before broadcast.
AfterRival == CASE late = 0 -> "check"
                [] late = 1 -> "estimate"
                [] OTHER -> "mine"
PublishRival ==
    /\ phase = "race" /\ prefix+40 <= Applied
    /\ SubmitFresh(40+prefix)
    /\ UNCHANGED <<cfg,p,chain,f,view,s,boot,w,history,ticket,sent,replica,attempts>>
    /\ online' = FALSE /\ rivals' = rivals+1
    /\ phase' = IF early = 1 THEN "restart" ELSE AfterRival
    /\ Sample(2,0)

\* At both restarts the retained EL contains the finalized height.
\* First check the self-link and empty Comet hash at the switch or
\* the two local hashes at 42. Collapse catch-up to the next sample.
ReopenReplica ==
    /\ phase \in {"restart","resume"} /\ ~online
    /\ c.final.height <= replica
    /\ UNCHANGED <<cfg,p,chain,f,view,s,inbox,jobs,boot,w,history,ticket,sent,rivals,attempts>>
    /\ CompareRecord(c.final, Slot257(c.final)) /\ Matched'
    /\ online' = TRUE /\ replica' = Applied
    /\ phase' = IF phase = "restart" THEN AfterRival ELSE "done"
    /\ Sample(IF phase = "restart" THEN 3 ELSE 6,0)

\* The same check runs at the start of a retry. A covering checkpoint
\* invalidates the old job immediately, without another provider call.
Recheck ==
    /\ phase \in {"check","retry","reprice"}
    /\ UNCHANGED <<vars,history,ticket,sent,rivals,online,replica,attempts>>
    /\ IF Frontier >= ticket.tip.height
       THEN /\ phase' = "drain" /\ Sample(4,2)
       ELSE /\ VerdictAtL1(ticket,ticket,TRUE) = "ok"
            /\ phase' = IF rivals = 0 /\ late = 1 THEN "race" ELSE "estimate"
            /\ UNCHANGED observed

\* AlreadySettled at estimation is retryable and has no receipt.
\* When the estimate succeeds first, separate it from inclusion.
Estimate ==
    /\ phase = "estimate"
    /\ UNCHANGED <<cfg,p,chain,f,view,s,jobs,boot,w,history,ticket,rivals,online,replica>>
    /\ attempts' = attempts+1
    /\ LET result == VerdictAtL1(ticket,ticket,TRUE) IN
       \/ /\ result = "settled" /\ UNCHANGED <<inbox,c,sent>>
          /\ phase' = "retry" /\ Sample(7,3)
       \/ /\ result = "ok"
          /\ IF late = 2 /\ rivals = 0
             THEN /\ UNCHANGED <<inbox,c,sent>>
                  /\ phase' = "race" /\ Sample(8,0)
             ELSE IF reverted = 1
                  THEN /\ FinalizeLanding /\ UNCHANGED <<inbox,sent,observed>>
                       /\ phase' = "second"
                  ELSE /\ Settle(ticket.tip) /\ sent' = sent+1
                       /\ phase' = "drain" /\ Sample(4,1)

\* The original transaction is mined in a later block than the rival.
\* A stale limit can fail while the job is still eligible. Preserve the
\* receipt, then recheck and re-estimate the very same job at the new tip.
Mine ==
    /\ phase = "mine"
    /\ UNCHANGED <<cfg,p,chain,f,view,s,jobs,boot,w,history,online,replica,
                   attempts,ticket,rivals>>
    /\ sent' = sent+1
    /\ LET verdict == VerdictAtL1(ticket,ticket,TRUE) IN
       \/ /\ verdict = "ok" /\ ~shortGas /\ Settle(ticket.tip)
          /\ UNCHANGED reverted /\ phase' = "drain" /\ Sample(4,1)
       \/ /\ verdict = "ok" /\ shortGas /\ UNCHANGED <<inbox,c>>
          /\ phase' = "reprice" /\ reverted' = 1 /\ Sample(9,4)
       \/ /\ verdict = "settled" /\ UNCHANGED <<inbox,c>>
          /\ phase' = "drain" /\ reverted' = reverted+1 /\ Sample(4,2)

\* The local L1 finalizes the block two behind the tip. The retry is
\* mined two blocks after the rival. FinalizeLanding above and Settle
\* below describe the same L1 block. No client step can intervene.
SecondReceipt ==
    /\ phase = "second" /\ VerdictAtL1(ticket,ticket,TRUE) = "ok"
    /\ Settle(ticket.tip) /\ sent' = sent+1
    /\ UNCHANGED <<cfg,p,chain,f,view,s,jobs,boot,w,history,online,replica,
                   attempts,ticket,rivals,observed>>
    /\ phase' = "prefix"

PrefixPlateau ==
    /\ phase = "prefix" /\ Applied = 43 /\ Committed = c.final /\ (online => Matched)
    /\ UNCHANGED <<vars,history,ticket,sent,rivals,online,replica,attempts>>
    /\ phase' = "drain" /\ Sample(4,1)

MatchNew ==
    /\ phase \in {"prefix","drain"} /\ online /\ c.final.height <= replica
    /\ UNCHANGED <<cfg,p,chain,f,view,s,inbox,jobs,boot,w,history,ticket,sent,rivals,
                   phase,online,replica,attempts,observed>>
    /\ ReadRecord /\ Matched'

Plateau ==
    /\ phase = "drain" /\ Applied = 44 /\ (online => Matched)
    /\ phase' = IF online THEN "done" ELSE "resume"
    /\ UNCHANGED <<vars,history,ticket,sent,rivals,online,replica,attempts>>
    /\ Sample(5,0)

OverlapNext ==
    /\ UNCHANGED <<prefix,early,late,shortGas>>
    /\ \/ /\ UNCHANGED reverted
          /\ AdvanceWindow \/ Hold \/ PublishRival \/ ReopenReplica \/ Recheck
             \/ Estimate \/ SecondReceipt \/ PrefixPlateau \/ MatchNew \/ Plateau
       \/ Mine
    /\ Exporting \/ \E log \in Logs :
         Len(observed') <= Len(log) /\ observed' = SubSeq(log,1,Len(observed'))

EventOrder ==
    <<1>> \o (IF late = 2 THEN <<8>> ELSE <<>>) \o <<2>>
      \o (IF early = 1 THEN <<3>> ELSE <<>>)
      \o (IF late = 1 /\ prefix = 2 THEN <<7>> ELSE <<>>)
      \o (IF shortGas THEN <<9>> ELSE <<>>)
      \o <<4,5>> \o (IF early = 0 THEN <<6>> ELSE <<>>)

OverlapOrder ==
    /\ SwitchOrigin
    /\ phase = "restart" => AtGenesis
    /\ phase = "resume" => ~AtStart
    /\ replica = (IF online THEN Applied ELSE 42)
    /\ c.matched.height <= replica
    /\ ~online => c.matched.height = 40
    /\ rivals = 1 => /\ 40+prefix \in DOMAIN inbox.records
                     /\ inbox.records[40+prefix].leaf = Cut(40+prefix)
    /\ sent \in 0..2 /\ reverted \in 0..sent /\ reverted <= 1
    /\ sent > reverted => /\ prefix = 1 /\ Frontier = 42
                          /\ 42 \in DOMAIN inbox.records
                          /\ inbox.records[42].parent = 41
    /\ reverted > 0 => late = 2 /\ (shortGas \/ prefix = 2)
    /\ reverted > 0 /\ prefix = 2 => /\ 42 \in DOMAIN inbox.records
                                     /\ inbox.records[42].parent = 40
    /\ phase = "reprice" => shortGas /\ Frontier = 41 /\ attempts = 1
                             /\ sent = 1 /\ reverted = 1
    /\ phase \in {"second","prefix"} => shortGas /\ c.final.height = 41
                       /\ attempts = 2 /\ reverted = 1
    /\ phase = "prefix" => Frontier = 42 /\ sent = 2
    /\ phase = "mine" => rivals = 1 /\ attempts = 1 /\ sent = 0
    /\ phase \notin {"fill","hold"} => ticket = Packet(40,42)
    /\ phase = "retry" => prefix = 2 /\ late = 1 /\ sent = 0 /\ attempts = 1
    /\ phase = "done" =>
         /\ online /\ Matched /\ Applied = 44 /\ Committed = c.final
         /\ c.final.height = 42 /\ sent-reverted = 2-prefix /\ rivals = 1
         /\ Len(observed) = Len(EventOrder)
    /\ Len(observed) <= Len(EventOrder)
    /\ \A i \in DOMAIN observed :
         LET row == observed[i]
             event == row[4]
             before == event \in {1,8}
             live == before \/ event = 6 \/ (event # 2 /\ early = 1)
             confirmed == event \in {5,6}
             resolved == confirmed \/ event = 4
             again == shortGas /\ resolved
             estimated == (late = 2 /\ event # 1) \/ event = 7
                          \/ (resolved /\ (prefix = 1 \/ late = 1))
         IN /\ event = EventOrder[i]
            /\ row[5] = 2
            /\ row[6] = (IF before THEN 0 ELSE IF resolved THEN 2 ELSE prefix)
            /\ row[7] = (IF confirmed THEN 2 ELSE IF again THEN 1 ELSE 0)
            /\ row[8] = (IF resolved /\ prefix = 1 THEN 1 ELSE 0)
            /\ row[9] = (IF again THEN 2 ELSE IF event = 9 \/
                             (resolved /\ (prefix = 1 \/ late = 2)) THEN 1 ELSE 0)
            /\ row[10] = (IF before THEN 0 ELSE 1)
            /\ row[11] = row[7]+2 /\ row[12] = (IF live THEN 1 ELSE 0)
            /\ row[13] = (IF live THEN row[11] ELSE 2)
            /\ row[14] = (IF live THEN row[7] ELSE 0)
            /\ row[15] = (IF again THEN 2 ELSE IF estimated THEN 1 ELSE 0)
            /\ row[16] = CASE event = 7 -> 3 [] event = 9 -> 4
                           [] event = 4 -> prefix [] OTHER -> 0
            /\ row[17] = (IF event = 9 \/ again \/ (resolved /\ late = 2 /\ prefix = 2)
                           THEN 1 ELSE 0)

Report ==
    IF phase = "done" /\ (Exporting \/ observed \in Logs)
    THEN PrintT("ETNA " \o ToString(observed))
    ELSE TRUE
=============================================================================
