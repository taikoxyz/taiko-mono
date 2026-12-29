------------------------- MODULE RunnerLoopTrace --------------------------
EXTENDS Naturals, Sequences, TLC, TraceData, LanderStep
VARIABLES mode, rival, due, delay, frontier, job, failures, history
loopVars == <<mode,rival,due,delay,frontier,job,failures,history>>

\* One continuously running lander with six-block batches. The second
\* job meets a busy provider (0), proof deadlines (1), mined reverts (2)
\* or a refused estimate while a full rival landing is pending (3).
\* An independent landing at second 60 may cover part or all of that job.
Tip == 18
Vacant == [p |-> 0, h |-> 0, held |-> 0]
Bit(b) == IF b THEN 1 ELSE 0
Min(a,b) == IF a < b THEN a ELSE b
LoopInit ==
    /\ mode \in 0..3 /\ rival \in {0,9,12}
    /\ mode = 3 => rival \in {0,12}
    /\ Exporting => rival = <<0,9,12,0>>[mode+1]
    /\ due = 0 /\ delay = 10 /\ frontier = 0
    /\ job = Vacant /\ failures = 0 /\ history = <<>>

\* End at the first poll that starts caught up. A stale retained job
\* consumes a poll before the runner can build from the new checkpoint.
Done == history # <<>> /\ history[Len(history)][5] = Tip
LoopNext ==
    /\ ~Done /\ UNCHANGED <<mode,rival>>
    /\ LET start == IF due >= 60 /\ rival > frontier THEN rival ELSE frontier
           fresh == job.held = 0
           p == IF fresh THEN start ELSE job.p
           h == IF fresh THEN Min(start+6,Tip) ELSE job.h
           active == start < h
           fault == active /\ p = 6 /\ failures < 3
           reply == IF ~fault THEN 0 ELSE IF mode >= 2 THEN 3 ELSE 1
           proving == active /\ job.held # 2
           sending == active /\ reply # 1
           receipt == sending /\ ~(fault /\ mode = 3)
           held == Retained(active,reply,sending)
           result == PollResult(fresh /\ ~active,FALSE,held,sending)
           retry == result \in {5,6}
           spent == IF fault /\ mode = 1 THEN 5 ELSE 0
       IN /\ due' = due + spent + (IF retry THEN delay ELSE 10)
          /\ delay' = IF retry THEN Min(2*delay,30) ELSE 10
          /\ frontier' = IF result = 3 THEN h ELSE start
          /\ job' = IF held = 0 THEN Vacant ELSE [p |-> p, h |-> h, held |-> held]
          /\ failures' = failures + Bit(fault)
          /\ history' = Append(history,
              <<mode,rival,Len(history)+1,due,start,
                IF active THEN p ELSE 0, IF active THEN h ELSE 0,
                IF active /\ fresh THEN h-p ELSE 0, Bit(proving), Bit(sending),frontier',spent,Bit(receipt)>>)
    /\ Exporting \/ \E log \in Logs :
         Len(history') <= Len(log) /\ history' = SubSeq(log,1,Len(history'))

\* Independent checkpoints for the bounded clock. A deadline consumes
\* five seconds before a new delay starts. A successful poll or a discarded
\* job restores ordinary polling even if the last delay reached its cap.
Times == IF mode = 1 THEN <<0,10,25,50,85,95,105>> ELSE <<0,10,20,40,70,80,90>>
Expected(i) ==
    CASE i = 1 -> <<0,0,6,6,1,1,6>>
      [] i \in 2..4 -> <<6,6,12,IF i = 2 THEN 6 ELSE 0,Bit(i = 2 \/ mode < 2),Bit(mode >= 2),6>>
      [] i = 5 /\ rival = 12 -> <<12,0,0,0,0,0,12>>
      [] i = 5 -> <<IF rival = 9 THEN 9 ELSE 6,6,12,0,Bit(mode < 2),1,12>>
      [] i = 6 -> <<12,12,18,6,1,1,18>>
      [] OTHER -> <<18,0,0,0,0,0,18>>
LoopOrder ==
    /\ Len(history) <= 7
    /\ \A i \in DOMAIN history :
         LET pending == IF mode = 1 /\ i \in 2..4 THEN 5 ELSE 0
             receipts == CASE i \in 2..4 -> Bit(mode = 2)
                           [] i = 5 -> Bit(rival # 12)
                           [] OTHER -> Bit(i \in {1,6})
         IN history[i] = <<mode,rival,i,Times[i]>> \o Expected(i) \o <<pending,receipts>>
    /\ Done => Len(history) = 7 /\ failures = 3 /\ job = Vacant
    /\ Exporting /\ ~Done => ENABLED LoopNext
LoopSpec == LoopInit /\ [][LoopNext]_loopVars /\ WF_loopVars(LoopNext)
LoopProgress == (Exporting /\ failures = 3) ~> Done
Report ==
    IF Done /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history)) ELSE TRUE
============================================================================
