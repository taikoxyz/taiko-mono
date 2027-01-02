-------------------------- MODULE LanderReorgTrace --------------------------
EXTENDS PressureSteps

\* A local runner prepares (2,4] on A. B can reach the same tip with a
\* different set of landings. The proof's L1 reference is common to both.
VARIABLES timing, path, shortGas, stage, turn, ticket, calls, onB, base, old, observed
landerVars == <<vars,history,timing,path,shortGas,stage,turn,ticket,calls,onB,base,old,observed>>
BranchState == [cut |-> c, book |-> inbox]
LanderInit ==
    /\ WindowInit([ProofWindow EXCEPT !.limit = 4])
    /\ timing \in 0..2 /\ path \in 0..5
    /\ Exporting \/ \E log \in Logs : <<timing,path>> = SubSeq(log[1],1,2)
    /\ shortGas \in IF timing = 1 /\ path = 3 THEN BOOLEAN ELSE {FALSE}
    /\ stage = "fill" /\ turn = 1 /\ ticket = <<>> /\ observed = <<>>
    /\ calls = [proved |-> 0, quotes |-> 0, missing |-> 0, sent |-> 0, nonce |-> 0]
    /\ onB = FALSE /\ base = BranchState /\ old = base

\* Keep the original settlement order on each history. The selected
\* checkpoint can move backwards only when switching away from A.
AHistory == INSTANCE Etna WITH c <- (IF onB THEN old.cut ELSE c),
                               inbox <- (IF onB THEN old.book ELSE inbox)
BeforeB == ~onB /\ stage # "fill"
BHistory == INSTANCE Etna WITH c <- (IF BeforeB THEN base.cut ELSE c),
                               inbox <- (IF BeforeB THEN base.book ELSE inbox)
Stable == <<cfg,p,chain,f,view,s,jobs,boot,w,history>>
Flag(b) == IF b THEN 1 ELSE 0
Mask == 2*Flag(42 \in DOMAIN inbox.records) + 4*Flag(43 \in DOMAIN inbox.records)
        + 8*Flag(44 \in DOMAIN inbox.records)
Sample(e,job,receipt,outcome) ==
    LET lo == IF job = <<>> THEN 0 ELSE job.parent.height-40
        hi == IF job = <<>> THEN 0 ELSE job.tip.height-40
    IN observed' = Append(observed, <<timing,path,e,turn,lo,hi,calls'.proved,
        calls'.quotes,calls'.quotes,calls'.missing,calls'.sent,receipt,outcome,
        Frontier'-40,Mask',inbox'.records[Frontier'].parent-40,calls'.nonce,Flag(calls'.nonce > 0)>>)

Fill ==
    /\ stage = "fill" /\ PressureStep /\ Frontier' = Frontier
    /\ stage' = IF Applied' = 44 THEN "first" ELSE "fill"
    /\ base' = BranchState'
    /\ UNCHANGED <<onB,old,turn,ticket,calls,observed>>

LandOther(h) ==
    LET tx == Packet(Frontier,h)
    IN /\ VerdictAtL1(tx,tx,TRUE) = "ok" /\ Settle(tx.tip)
Rival ==
    /\ UNCHANGED <<Stable,onB,base,old,turn,ticket,calls,observed>>
    /\ \/ /\ stage = "first" /\ LandOther(42) /\ stage' = "build"
       \/ /\ stage = "prefix"
          /\ IF path \in {1,3,5} THEN LandOther(42) ELSE UNCHANGED <<c,inbox>>
          /\ stage' = "tip"
       \/ /\ stage = "tip"
          /\ IF path < 2 THEN UNCHANGED <<c,inbox>> ELSE LandOther(IF path < 4 THEN 43 ELSE 44)
          /\ stage' = "resume"

Build ==
    /\ stage = "build" /\ Frontier < Applied
    /\ ticket' = Packet(Frontier,Applied)
    /\ calls' = [calls EXCEPT !.proved = @+1]
    /\ stage' = IF ~onB /\ timing = 0 THEN "switch" ELSE "check"
    /\ UNCHANGED <<vars,history,onB,base,old,turn>>
    /\ Sample(1,ticket',0,0)

\* The call counts belong to the process. Replacing A restores the
\* sender's canonical nonce and fees, without erasing the earlier calls.
Replace ==
    /\ stage = "switch" /\ ~onB /\ onB' = TRUE
    /\ old' = BranchState /\ c' = base.cut /\ inbox' = base.book
    /\ calls' = [calls EXCEPT !.nonce = 0] /\ stage' = "prefix"
    /\ UNCHANGED <<Stable,base,turn,ticket,observed>>
ResumeRunner ==
    /\ stage = "resume" /\ UNCHANGED <<vars,history,onB,base,old,ticket,calls>>
    /\ stage' = <<"check","mine","build">>[timing+1]
    /\ turn' = IF timing = 2 THEN turn+1 ELSE turn
    \* For a completed call this labels the orphaned observation only.
    /\ Sample(3,IF timing = 2 THEN Packet(42,44) ELSE ticket,0,0)

\* The runner checks the current cut. Only the contract checks whether
\* an earlier parent is still present when that cut is inside the batch.
Current ==
    /\ ticket.generation = inbox.generation
    /\ ticket.parent.height <= Frontier /\ Frontier < ticket.tip.height
    /\ LET i == Frontier - ticket.parent.height
       IN (IF i = 0 THEN ticket.parent ELSE ticket.leaves[i]) = inbox.records[Frontier].leaf
Rebuild ==
    /\ ticket' = <<>> /\ stage' = "build" /\ turn' = turn+1
    /\ Sample(4,ticket,0,2)
Check ==
    /\ stage = "check" /\ UNCHANGED <<vars,history,onB,base,old>>
    /\ IF ~Current THEN UNCHANGED calls /\ Rebuild
       ELSE LET verdict == VerdictAtL1(ticket,ticket,TRUE)
            IN /\ calls' = [calls EXCEPT !.quotes = @+1, !.missing = @+Flag(verdict = "missing")]
               /\ IF verdict = "missing" THEN Rebuild
                  ELSE /\ verdict = "ok" /\ UNCHANGED <<turn,ticket>>
                       /\ IF ~onB /\ timing = 1
                          THEN stage' = "switch" /\ Sample(2,ticket,0,0)
                          ELSE stage' = "mine" /\ UNCHANGED observed

\* A revert costs a nonce. A still-current job survives the retryable
\* error, so the next poll can hit a different estimate without proving.
Mine ==
    /\ stage = "mine" /\ UNCHANGED <<Stable,onB,base,old>>
    /\ calls' = [calls EXCEPT !.sent = @+1, !.nonce = @+1]
    /\ LET verdict == VerdictAtL1(ticket,ticket,TRUE)
           receipt == CASE verdict = "range" -> 2 [] verdict = "missing" -> 3
                        [] verdict = "settled" -> 4
                        [] verdict = "ok" -> IF shortGas /\ turn = 1 THEN 5 ELSE 1
           retry == receipt # 1 /\ Current
           leave == ~onB /\ timing = 2
       IN /\ IF receipt = 1 THEN Settle(ticket.tip) ELSE UNCHANGED <<c,inbox>>
          /\ ticket' = IF retry THEN ticket ELSE <<>>
          /\ stage' = IF leave THEN "switch" ELSE IF retry THEN "check" ELSE "build"
          /\ turn' = IF leave THEN turn ELSE turn+1
          /\ Sample(4,ticket,receipt,IF receipt = 1 THEN 3 ELSE IF retry THEN 4 ELSE 2)

Idle ==
    /\ stage = "build" /\ Frontier = Applied /\ stage' = "done"
    /\ UNCHANGED <<vars,history,onB,base,old,turn,ticket,calls>>
    /\ Sample(4,ticket,0,1)
LanderNext ==
    /\ UNCHANGED <<timing,path,shortGas>>
    /\ Fill \/ Rival \/ Build \/ Replace \/ ResumeRunner \/ Check \/ Mine \/ Idle
    /\ Exporting \/ \E log \in Logs :
          Len(observed') <= Len(log) /\ observed' = SubSeq(log,1,Len(observed'))

\* Independent oracle for the first poll. A different parent history at
\* height three affects estimation and inclusion, even when both cuts match.
FirstResult ==
    CASE timing = 2 -> <<1,3>>
      [] timing = 0 -> IF path \in {1,3} THEN <<1,3>> ELSE <<0,2>>
      [] path = 0 -> <<2,2>>
      [] path = 2 -> <<3,4>>
      [] path >= 4 -> <<4,2>>
      [] OTHER -> IF shortGas THEN <<5,4>> ELSE <<1,3>>
LostParent == timing # 2 /\ path = 2
NewProof == path \in {0,2} \/ (timing = 2 /\ path \in {1,3})
AnotherQuote == FirstResult[2] = 4
BTip == <<0,2,3,3,4,4>>[path+1]
BMask == <<0,2,4,6,8,10>>[path+1]
ExpectedEvents ==
    <<<<1,3,4>>,<<1,2,3,4>>,<<1,4,3>>>>[timing+1]
    \o (IF AnotherQuote THEN <<4>> ELSE <<>>)
    \o (IF NewProof THEN <<1,4>> ELSE <<>>) \o <<4>>

ReturnOK(i) ==
    LET row == observed[i]
        e == row[3]
        poll == IF e = 3 THEN 1 ELSE 1+Cardinality({j \in 1..(i-1) : observed[j][3] = 4})
        idle == i = Len(ExpectedEvents)
        fresh == NewProof /\ poll = 2+Flag(AnotherQuote)
        first == poll = 1 /\ e = 4
        stale == (first /\ timing = 0 /\ LostParent) \/ (poll = 2 /\ timing = 1 /\ LostParent)
        result == CASE e # 4 -> <<0,0>> [] idle -> <<0,1>> [] first -> FirstResult
                    [] stale -> <<0,2>> [] OTHER -> <<1,3>>
        prior == IF i = 1 THEN [n \in 1..18 |-> 0] ELSE observed[i-1]
        charge == Flag(result[1] # 0)
        missing == Flag(stale)
        quote == IF e = 2 THEN 1 ELSE IF first /\ timing = 1 THEN 0 ELSE charge+missing
        nonce == IF e = 3 THEN 0 ELSE prior[17]+charge
        writes == result[1] = 1
        tip == CASE (e = 1 /\ i = 1) \/ e = 2 -> 2 [] e = 3 -> BTip
                 [] writes -> 4 [] OTHER -> prior[14]
        mask == CASE i = 1 -> 2 [] e = 3 -> BMask [] writes -> prior[15]+8 [] OTHER -> prior[15]
        parent == CASE e = 3 -> IF path \in {3,5} THEN 2 ELSE 0
                    [] writes -> prior[14] [] OTHER -> prior[16]
    IN /\ e = ExpectedEvents[i] /\ row[4] = poll
       /\ row[5] = IF idle THEN 0 ELSE IF fresh THEN BTip ELSE 2
       /\ row[6] = IF idle THEN 0 ELSE 4
       /\ SubSeq(row,7,11) = <<prior[7]+Flag(e=1),prior[8]+quote,prior[9]+quote,
                                prior[10]+missing,prior[11]+charge>>
       /\ SubSeq(row,12,18) = result \o <<tip,mask,parent,nonce,Flag(nonce > 0)>>

LanderOrder ==
    /\ SwitchOrigin /\ c.final = ParentCut /\ Len(observed) <= Len(ExpectedEvents)
    /\ \A i \in DOMAIN observed : ReturnOK(i)
    /\ ticket # <<>> => ticket = Packet(ticket.parent.height,44)
    /\ stage = "done" =>
         /\ onB /\ ticket = <<>> /\ Frontier = 44 /\ Len(observed) = Len(ExpectedEvents)
         /\ calls.proved = 1+Flag(NewProof) /\ calls.missing = Flag(LostParent)
         /\ calls.nonce = calls.sent-Flag(timing = 2)
LanderSpec == LanderInit /\ [][LanderNext]_landerVars /\ WF_landerVars(LanderNext)
LanderProgress ==
    /\ AHistory!Order /\ BHistory!Order /\ [][CheckpointOrder]_vars
    /\ (Exporting /\ stage = "fill") ~> (stage = "done")
LanderReport ==
    IF stage = "done" /\ (Exporting \/ observed \in Logs)
    THEN PrintT("ETNA " \o ToString(observed)) ELSE TRUE
============================================================================
