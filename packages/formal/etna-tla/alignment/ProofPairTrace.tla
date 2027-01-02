-------------------------- MODULE ProofPairTrace ---------------------------
EXTENDS Naturals, Sequences, TLC, TraceData, LanderStep
VARIABLES mode, first, history

\* One Runner, a decided tip at 12 and a checkpoint at zero. The server
\* waits for both submissions. Masks 1 and 2 denote SGX and SP1.
\* 0 success, 1 busy, 2 capacity, 3 receipt revert, 4 cancellation,
\* 5 rival covers the tip, 6 busy with the sibling pending, 7 SGX only.
PairInit ==
    /\ mode \in 0..7 /\ first \in (IF mode = 7 THEN {1} ELSE {1,2})
    /\ Exporting => first = (IF mode = 7 THEN 1 ELSE 1 + (mode % 2))
    /\ history = <<>>

Required == IF mode = 7 THEN 1 ELSE 3
Reply == IF mode = 6 THEN 1 ELSE IF mode \in 1..4 THEN mode ELSE 0
Rival == CASE mode \in {1,4} -> 6 [] mode = 5 -> 12 [] OTHER -> 0
Retry == mode \in {1,2,3,4,6}
Done == Len(history) = (IF Retry THEN 5 ELSE 3)
Bit(b) == IF b THEN 1 ELSE 0
Sample(p,h,posted,ready,failed,reads,held,result,sent,cut,provider) ==
    history' = Append(history,
        <<mode,first,Len(history)+1,p,h,posted,ready,failed,reads,held,result,sent,cut,provider>>)

\* The first two observations are inside the HTTP server. The other
\* task cannot release a successful result to the lander on its own.
Register ==
    /\ Len(history) = 0
    /\ Sample(0,12,Required,0,0,12,0,0,0,0,0)
Release ==
    /\ Len(history) = 1
    /\ LET fail == mode = 6
       IN Sample(0,12,Required,IF fail THEN 0 ELSE first,
                 IF fail THEN first ELSE 0,12,0,0,0,0,0)
Return ==
    /\ Len(history) = 2
    /\ LET ready == IF Reply \in {0,3} THEN Required ELSE history[2][7]
           failed == CASE mode = 6 -> first [] ready = Required -> 0 [] OTHER -> 3-first
           provider == CASE Reply = 1 -> 2 [] Reply = 2 -> 3 [] Reply = 4 -> 4 [] OTHER -> 1
           send == ready = Required /\ Rival < 12
           held == Retained(TRUE,Reply,send)
           result == PollResult(FALSE,FALSE,held,send)
       IN Sample(0,12,Required,ready,failed,12,held,result,Bit(send),
                 IF result = 3 THEN 12 ELSE Rival,provider)

\* Read the checkpoint again immediately before the second poll. A rival
\* can land after a reverted receipt while the runner still holds both proofs.
BeginRetry ==
    /\ Len(history) = 3 /\ Retry
    /\ LET prev == history[3]
           held == prev[10]
           cut == IF mode = 3 THEN 6 ELSE prev[13]
       IN Sample(0,IF held = 0 THEN 0 ELSE prev[5],0,0,0,0,held,0,0,cut,0)

\* On the second poll the service has completed all requested tasks.
\* An earlier transaction revert can skip the service entirely.
PollAgain ==
    /\ Len(history) = 4 /\ Retry
    /\ LET prev == history[4]
           held == prev[10]
           p == IF held # 0 THEN prev[4] ELSE prev[13]
           h == IF Reply = 2 THEN 12 \div 2 ELSE 12
           reads == IF held = 0 THEN h-p ELSE 0
           request == IF held = 2 THEN 0 ELSE Required
       IN Sample(p,h,request,request,0,reads,0,PollResult(FALSE,FALSE,0,TRUE),1,h,Bit(request # 0))

PairNext ==
    /\ UNCHANGED <<mode,first>>
    /\ Register \/ Release \/ Return \/ BeginRetry \/ PollAgain
    /\ Exporting \/ \E log \in Logs :
         Len(history') <= Len(log) /\ history' = SubSeq(log,1,Len(history'))

\* Expected postconditions, independent of the retry and poll operators.
PairOrder ==
    /\ \A i \in DOMAIN history :
         LET r == history[i]
         IN /\ r[3] = i /\ (i # 4 => r[4] < r[5]) /\ r[5] <= 12
            /\ r[12] = 1 => (r[7] = Required \/ (i = 5 /\ history[4][10] = 2)) /\ r[8] = 0
            /\ i <= 3 => <<r[4],r[5],r[6],r[9]>> = <<0,12,Required,12>>
            /\ i < 3 => SubSeq(r,10,14) = <<0,0,0,0,0>>
            /\ i = 1 => r[7] = 0 /\ r[8] = 0
            /\ i = 2 => <<r[7],r[8]>> = (IF mode = 6 THEN <<0,first>> ELSE <<first,0>>)
            /\ i = 3 =>
                /\ r[14] = CASE mode \in {1,6} -> 2 [] mode = 2 -> 3
                                [] mode = 4 -> 4 [] OTHER -> 1
                /\ <<r[7],r[8]>> = CASE mode = 6 -> <<0,first>>
                                      [] mode \in {1,2,4} -> <<first,3-first>>
                                      [] OTHER -> <<Required,0>>
                /\ SubSeq(r,10,13) =
                   CASE mode \in {0,7} -> <<0,3,1,12>>
                     [] mode = 1 -> <<1,5,0,6>>
                     [] mode = 2 -> <<0,2,0,0>>
                     [] mode = 3 -> <<2,6,1,0>>
                     [] mode = 4 -> <<0,2,0,6>>
                     [] mode = 5 -> <<0,2,0,12>>
                     [] mode = 6 -> <<1,5,0,0>>
            /\ i = 4 =>
                /\ r[10] = history[3][10]
                /\ SubSeq(r,4,9) = <<0,IF r[10] = 0 THEN 0 ELSE 12,0,0,0,0>>
                /\ SubSeq(r,11,14) = <<0,0,IF mode \in {1,3,4} THEN 6 ELSE 0,0>>
            /\ i = 5 =>
                /\ SubSeq(r,4,9) =
                   CASE mode = 2 -> <<0,6,3,3,0,6>>
                     [] mode = 3 -> <<0,12,0,0,0,0>>
                     [] mode = 4 -> <<6,12,3,3,0,6>>
                     [] OTHER -> <<0,12,3,3,0,0>>
                /\ SubSeq(r,10,14) = <<0,3,1,r[5],IF mode = 3 THEN 0 ELSE 1>>
    /\ Done => history[Len(history)][13] = (IF mode = 2 THEN 6 ELSE 12)

Report ==
    IF Done /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history)) ELSE TRUE
============================================================================
