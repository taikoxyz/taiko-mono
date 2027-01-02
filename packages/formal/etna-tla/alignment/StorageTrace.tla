--------------------------- MODULE StorageTrace ---------------------------
EXTENDS Etna, TLC, TraceData
VARIABLES history, mode

Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit == Init /\ mode \in 1..7 /\ history = <<>> /\ Compatible
LastStep == IF history = <<>> THEN 0 ELSE history[Len(history)][2]
Complete == LastStep = (IF mode = 7 THEN 7 ELSE 4)

\* Info and the durable store share a height in the model. The client
\* measures each separately. EL execution can lead both by one block.
Sample(step,result) ==
    history' = Append(history, <<mode, step, result, Applied', Applied',
                      IF Pending45' THEN 45 ELSE 0, ExecutionHead',
                      IF s'.evidence = "none" THEN 0 ELSE 1, IF Trusted' THEN 1 ELSE 0,
                      IF step \in {2,5} /\ Trusted THEN ExecutionHead' ELSE 0,
                      IF step \in {2,5} THEN c.cuts[4].height ELSE 0>>)
TraceNext ==
    /\ ~Complete /\ Next /\ UNCHANGED mode
    /\ CASE LastStep = 0 ->
                IF Decided' = 45 THEN Decide45 /\ Sample(1,0)
                ELSE ~c'.waitedForRecord /\ UNCHANGED history
          [] LastStep = 1 -> Finalize45 /\ Sample(2,0)
          [] LastStep = 2 /\ mode # 1 -> FailWrite /\ Sample(3,1)
          [] LastStep = 3 /\ mode = 3 /\ f.write.errors = 1 -> FailWrite /\ Sample(3,1)
          [] LastStep = 3 /\ (mode = 6 \/ (mode = 3 /\ f.write.errors = 2)) ->
                RepeatFinalize /\ Sample(5,0)
          [] (LastStep = 3 /\ mode \in {4,5} /\ ~Reopened)
             \/ (LastStep = 5 /\ mode = 6 /\ ~Reopened)
             \/ (LastStep = 4 /\ mode = 7) -> Reopen45 /\ Sample(6,0)
          [] LastStep = 6 /\ mode \in {4,7} -> EmptyCommit /\ Sample(7,2)
          [] (LastStep = 6 /\ mode \in {5,6}) \/ (LastStep = 7 /\ mode = 4) ->
                IF s.replay.stage = "open" THEN BeginReplay /\ UNCHANGED history
                ELSE ReplayResponse /\ Sample(5,0)
          [] LastStep = 5 /\ mode = 5 -> FailWrite /\ Sample(3,1)
          [] OTHER -> (Commit45 \/ ReplayCommit) /\ Sample(4,0)
    /\ Compatible'
Report ==
    IF Complete /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
===========================================================================
