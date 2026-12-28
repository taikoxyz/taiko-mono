---------------------------- MODULE WriteTrace ----------------------------
EXTENDS Etna, TLC, TraceData
VARIABLES history, mode

\* RECOV-8-7. Compare the same failed write with and without a fresh app.
\* A launcher exit and an Info read do not by themselves change app state.
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit == Init /\ mode \in 1..7 /\ history = <<>> /\ Compatible
LastEvent == IF history = <<>> THEN 0 ELSE history[Len(history)][2]
Cold == mode = 2 \/ mode \in 4..7
RefreshAfter == IF mode \in 4..7 THEN mode ELSE 0
Sample(event,comet) ==
    history' = Append(history, <<mode,event,Applied',Applied',
                       IF Pending45' THEN 45 ELSE 0,ExecutionHead',
                       IF s'.evidence = "none" THEN 0 ELSE 1,
                       IF Trusted' THEN 1 ELSE 0,comet>>)

\* A successful poll on the fresh app may precede Info, FinalizeBlock,
\* Commit or the Comet state save. Resume at the same barrier afterwards.
Barrier == IF LastEvent = 10 THEN history[Len(history)-1][2] ELSE LastEvent
ResumeWrite ==
    CASE LastEvent = 4 /\ Cold /\ ~Reopened -> Next /\ Reopen45 /\ UNCHANGED history
      [] LastEvent = RefreshAfter /\ Reopened ->
            /\ Next
            /\ \/ FinalizeLanding /\ UNCHANGED history
               \/ ReadRecord /\ ~c'.waitedForRecord /\ Sample(10,0)
      [] OTHER ->
            \* Mode 3 probes another failed Commit without a following Flush.
            CASE Barrier = 4 /\ mode = 3 -> Next /\ FailWrite /\ Sample(9,0)
              [] (Barrier = 4 /\ mode = 1) \/ Barrier = 9 -> UNCHANGED vars /\ Sample(5,0)
              [] Barrier = 4 /\ Cold -> Next /\ BeginReplay /\ Sample(5,0)
              [] Barrier = 5 -> Next /\ (RepeatFinalize \/ ReplayResponse) /\ Sample(6,0)
              [] Barrier = 6 -> Next /\ (Commit45 \/ ReplayCommit) /\ Sample(7,0)
              [] Barrier = 7 ->
                    /\ IF Reopened THEN Next /\ SaveCometState ELSE UNCHANGED vars
                    /\ Sample(8,Decided)
TraceNext ==
    /\ LastEvent # 8 /\ UNCHANGED mode
    /\ CASE history = <<>> ->
                /\ Next /\ ~c'.waitedForRecord
                /\ IF Decided' = 45
                   THEN Decide45 /\ history' = << <<mode,0,IF Cold THEN 1 ELSE 0,
                                                   IF mode = 3 THEN 1 ELSE 0,RefreshAfter,0,0,0,0>> >>
                   ELSE UNCHANGED history
          [] history # <<>> /\ LastEvent = 0 -> UNCHANGED vars /\ Sample(1,0)
          [] LastEvent = 1 -> Next /\ Finalize45 /\ Sample(2,0)
          [] LastEvent = 2 -> Next /\ FailWrite /\ Sample(3,0)
          [] LastEvent = 3 -> UNCHANGED vars /\ Sample(4,Applied)
          [] OTHER -> ResumeWrite
    /\ Compatible'
Report ==
    IF LastEvent = 8 /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
===========================================================================
