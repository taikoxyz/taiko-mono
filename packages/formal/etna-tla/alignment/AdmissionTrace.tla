------------------------ MODULE AdmissionTrace ------------------------
EXTENDS Etna, TLC, TraceData
VARIABLES history, mode

\* Hold either the observer just before exec or the new process just
\* after its owner write. The app's timer is replaced by scheduled reads.
AfterWrite == mode \in {201,221,282,302}
GenerationChange == mode \in {211,221,251,322,342,352,362,372,392,402,462}
Unpolled == ProposalRefresh \/ CheckpointExit \/ mode \in {241,251,292,322,332,342,352,362,372}
NoPublication == mode \in {312,382}
SinglePoll == mode \in {191,262}
SecondExec == mode \in {181,272}
AtBarrier == s.launch = IF AfterWrite THEN "written" ELSE "requested"
LastStep == history[Len(history)][2]
Complete ==
    IF CheckpointExit THEN s.evidence = "blocked"
    ELSE IF Replay45 THEN s.launch = "exited" \/ (s.launch = "reopening" /\ s.phase = "halted")
                      \/ (s.replay.stage = "done" /\ Trusted)
    ELSE IF CommitRefresh THEN s.launch = "exited" \/ (mode = 532 /\ Applied = 45)
    ELSE IF ProposalRefresh THEN s.launch = "exited" \/ (mode = 452 /\ s.vote45 # "none")
    ELSE IF GenerationExit THEN s.launch = "exited" \/ (mode = 382 /\ s.precommit45 = "nil")
    ELSE s.phase = "halted" \/
         (IF FirstVote THEN s.vote45 # "none"
          ELSE s.launch = "installed" /\ (~Unpolled \/ (mode = 241 /\ c.matched.height = 42)))
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))

\* Match OwnerTrace columns. Event 7 and phase 3 denote a disconnected
\* launcher and a fatal app stop. Keep the last head and target in that row.
Row(step, event) ==
    LET phase == CASE s.phase = "halted" -> 3
                   [] Trusted -> 2
                   [] c.matched = Unmatched -> 0
                   [] OTHER -> 1
        target == IF c.matched = Unmatched THEN 0
                  ELSE IF CheckpointExit /\ s.phase = "halted" THEN c.matched.height
                  ELSE c.final.height
        query == CASE event = 1 -> 3
                   [] event = 28 -> 2
                   [] event \in {2,3,22,23,24,25} -> 1
                   [] OTHER -> 0
        disk == CASE s.precommit45 = "block" -> 6
                  [] s.precommit45 = "nil" -> 4
                  [] s.vote45 # "none" -> 3
                  [] (ProposalRefresh \/ CheckpointExit) /\ s.prepare45 # "none" -> 5
                  [] OTHER -> Saved
    IN <<mode, step, Applied, phase, target, disk,
         IF s.launch \in {"written","installed","exited"} \/ Reopened THEN 1 ELSE 0,
         event, query, IF event \in {1,4,22,23,24,25} THEN 1 ELSE 0>>
Sample(step,event) == history' = Append(history, Row(step,event)')

AdmissionInit ==
    /\ Init /\ history = <<>>
    /\ mode \in IF ShutdownRace THEN {742,752,762}
               ELSE IF CheckpointExit THEN {692,702,712,722,732}
               ELSE IF Replay45 THEN {572,582,592,602,612,622,632,642,652,662,672,682}
               ELSE IF CommitRefresh THEN {472,482,492,502,512,522,532,542,552,562}
               ELSE IF ProposalRefresh THEN
                    (IF AdmissionStart = 40 THEN {392,402,462} ELSE {412,422,432,442,452})
               ELSE IF GenerationExit THEN {352,362,372,382}
               ELSE IF FirstVote THEN {262,272,282,292,302,312,322,332,342}
               ELSE {181,191,201,211,221,231,241,251}
TraceInit == AdmissionInit /\ Compatible

\* The prefix and initial negative launcher queries are observed before
\* the first trust refresh. Only the Go process restarts on this path.
PrepareObserver ==
    IF Applied < 44
    THEN Next /\ UNCHANGED <<s,c.matched,history>> /\ ~c'.waitedForRecord
    ELSE UNCHANGED vars /\ Sample(1,0)

\* Separate publication, observation of the new target, and the comparison
\* with the full record. A successful single poll combines the last two.
MoveTarget ==
    /\ ~NoPublication /\ Next /\ ~c'.waitedForRecord
    /\ \/ AtBarrier /\ ~GenerationChange
          /\ \/ Include /\ IF Unpolled THEN Sample(23,0) ELSE UNCHANGED history
             \/ ~Unpolled /\ FinalizeLanding
                /\ IF SinglePoll THEN UNCHANGED history ELSE Sample(19,0)
       \/ c.final.height = 42 /\ ReadRecord
          /\ IF SinglePoll THEN Sample(21,0)
             ELSE /\ SecondExec \/ mode \in {231,302}
                  /\ s.launch = CASE SecondExec -> "observer"
                                  [] mode = 302 -> "installed"
                                  [] OTHER -> "requested"
                  /\ Sample(20,0)
       \/ AtBarrier /\ GenerationChange
          /\ \/ Recover /\ IF Unpolled THEN Sample(24,0) ELSE UNCHANGED history
             \/ ~Unpolled /\ Discover /\ Sample(22,7)
       \* Delayed reads see the same publication after FilePV starts.
       \/ mode \in {241,251,292,322} /\ s.launch = "installed"
          /\ IF GenerationChange THEN Discover /\ Sample(26,7)
             ELSE \/ FinalizeLanding /\ Sample(25,0)
                  \/ mode = 241 /\ ReadRecord /\ Sample(20,0)

SampleVote ==
    /\ FirstPrevote
    /\ CASE s'.vote45 = "block" -> Sample(27,8)
         [] s'.prepare45 = "back_pressure" -> Sample(27,9)
         [] s'.prepare45 = "superseded" -> Sample(27,10)

\* Earlier projections observe the proposal and verdict only at the vote.
ObserveVote ==
    /\ FirstVote /\ ~ProposalRefresh /\ ~CheckpointExit /\ mode \notin {322,352}
    /\ LastStep = CASE mode = 292 -> 25 [] mode = 302 -> 20 [] OTHER -> 14
    /\ Next
    /\ \/ (SignProposal45 \/ Process45) /\ UNCHANGED history
       \/ SampleVote

\* Pause after the proposal signature and again after ProcessProposal.
\* Step 33 moves L1 to the next generation at the same landed checkpoint.
ObserveProposal ==
    /\ ProposalRefresh /\ Next
    /\ \/ LastStep = 14 /\ SignProposal45
          /\ CASE s'.prepare45 = "superseded" -> Sample(31,13)
               [] s'.prepare45 = "envelope" -> Sample(31,14)
       \/ ((mode \in {412,422,432} /\ LastStep = 31) \/ (mode = 442 /\ LastStep = 32))
          /\ Recover /\ Sample(33,0)
       \/ ((mode \in {402,442,452,462} /\ LastStep = 31) \/ (mode \in {422,432} /\ LastStep = 33))
          /\ Process45
          /\ IF s'.verdict45 = "accept" THEN Sample(32,16) ELSE Sample(32,15)
       \/ ((mode \in {432,452,462} /\ LastStep = 32) \/ (mode = 442 /\ LastStep = 33))
          /\ SampleVote

\* Move L1 at a selected barrier. The next worker poll is independent.
\* The state machine determines all signing and execution outcomes.
ChangeAfter ==
    CASE mode \in {472,482,492,502} -> 31
      [] mode = 542 -> 27 [] mode = 552 -> 34 [] mode = 562 -> 35
      [] mode = 512 -> 36 [] mode = 522 -> 37 [] OTHER -> 0
PollAfter ==
    CASE mode = 472 -> 34 [] mode = 482 -> 35 [] mode = 492 -> 36 [] OTHER -> 37
CrashAfter == IF mode < 632 THEN 36 ELSE 37
ObserveCommit ==
    /\ CommitRefresh /\ Next
    /\ Replay45 => LastStep \in {31,32,27,34,35} \/ (LastStep = 36 /\ CrashAfter = 37)
    /\ LET stage == IF LastStep = 33 THEN history[Len(history)-1][2] ELSE LastStep
       IN IF LastStep = ChangeAfter THEN Recover /\ Sample(33,0)
          ELSE IF stage = PollAfter THEN Discover /\ Sample(29,12)
          ELSE CASE stage = 31 -> Process45 /\ s'.verdict45 = "accept" /\ Sample(32,16)
                 [] stage = 32 -> SampleVote
                 [] stage = 27 -> Precommit45 /\ s'.precommit45 = "block" /\ Sample(34,17)
                 [] stage = 34 -> Decide45 /\ Sample(35,18)
                 [] stage = 35 -> Finalize45 /\ Sample(36,19)
                 [] stage = 36 -> Commit45 /\ Sample(37,20)
                 [] OTHER -> FALSE

\* Both cuts keep the block and the signing file. Each group schedules
\* the generation poll at four barriers and has two stable controls.
ReplayPoll ==
    CASE mode \in {572,632} -> 38 [] mode \in {582,642} -> 39
      [] mode \in {592,652} -> 40 [] mode \in {602,662} -> 41
      [] mode \in {612,672} -> 38 [] OTHER -> 41
ReplayChange == mode \notin {612,622,672,682}
HandshakeEvent ==
    (IF s.replay.path = "live" THEN 22 ELSE 23) + (IF s.replay.key THEN 2 ELSE 0)
ObserveReplay ==
    /\ Replay45 /\ Next
    /\ IF LastStep = CrashAfter /\ ReplayChange THEN Recover /\ Sample(33,0)
       ELSE IF LastStep \in {CrashAfter,33} THEN Reopen45 /\ Sample(38,21)
       ELSE IF LastStep = ReplayPoll
            THEN IF ReplayChange THEN Discover /\ Sample(29,12)
                 ELSE \/ FinalizeLanding /\ UNCHANGED history
                      \/ ReadRecord /\ ~c'.waitedForRecord /\ Sample(42,30)
       ELSE CASE LastStep \in {38,42} -> BeginReplay /\ Sample(39,HandshakeEvent)
              [] LastStep = 39 -> ReplayResponse /\ Sample(40,IF s.replay.path = "live" THEN 26 ELSE 27)
              [] LastStep = 40 ->
                   \/ ReplayCommit /\ UNCHANGED history
                   \/ SaveCometState /\ Sample(41,IF s.replay.key THEN 29 ELSE 28)
              [] OTHER -> FALSE

\* Release the worker before the vote, after the prevote or in the
\* precommit wait. Observe ABCI EOF and then reap the launcher.
ObserveExit ==
    /\ ExitRun /\ Next
    /\ \/ mode \in {372,382} /\ LastStep = 27 /\ Precommit45 /\ Sample(28,11)
       \/ /\ ~CommitRefresh /\ mode \notin {382,452} /\ Discover
          /\ LastStep = (CASE mode = 352 -> 14 [] mode = 372 -> 28
                           [] mode = 392 -> 31 [] mode = 412 -> 33
                           [] mode \in {402,422} -> 32 [] OTHER -> 27)
          /\ Sample(29,12)
       \/ ~ShutdownRace /\ LastStep = 29 /\ ExitLauncher /\ Sample(30,7)

\* Hold the launcher at one of five boundaries. The worker reads the new
\* landing without publishing another status before its fatal exit.
CheckpointBarrier ==
    CASE mode = 692 -> 14 [] mode = 702 -> 31 [] mode = 712 -> 32
      [] mode = 722 -> 27 [] mode = 732 -> 34
      [] mode = 752 -> 27 [] mode \in {742,762} -> 32
\* Hold both disconnect handlers while the stock consensus goroutine
\* finishes one or both votes. There is no live ABCI probe on this path.
ClosingVotes ==
    /\ ShutdownRace /\ LocalVoteWindow
    /\ CASE LastStep = 29 /\ mode # 752 ->
               FirstPrevote /\ s'.vote45 = "block" /\ Sample(44,8)
         [] (LastStep = 29 /\ mode = 752) \/ (LastStep = 44 /\ mode = 762) ->
               Precommit45 /\ s'.precommit45 = "block" /\ Sample(45,17)
         [] OTHER -> ExitLauncher /\ Sample(30,7)
ObserveCheckpoint ==
    /\ CheckpointExit /\ Next
    /\ IF LastStep = CheckpointBarrier
       THEN /\ CheckpointWorker
            /\ IF c'.revoked THEN Sample(29,12) ELSE UNCHANGED history
       ELSE CASE LastStep \in {29,44,45} -> ClosingVotes
              [] LastStep = 14 -> SignProposal45 /\ s'.prepare45 = "envelope" /\ Sample(31,14)
              [] LastStep = 31 -> Process45
                                  /\ IF s'.verdict45 = "accept" THEN Sample(32,16) ELSE Sample(32,15)
              [] LastStep = 32 -> SampleVote
              [] LastStep = 27 -> Precommit45 /\ s'.precommit45 = "block" /\ Sample(34,17)
              [] LastStep = 30 -> ReopenWithEvidence /\ Sample(43,31)
              [] OTHER -> FALSE

AdmissionNext ==
    /\ ~Complete /\ UNCHANGED mode
    /\ IF history = <<>> THEN PrepareObserver
       ELSE \/ LastStep = 1 /\ UNCHANGED vars /\ Sample(9,1)
            \/ LastStep = 9 /\ Next /\ ReadRecord /\ ~c'.waitedForRecord /\ Sample(3,0)
            \/ Next /\ RequestExec /\ Sample(12,2)
            \/ MoveTarget
            \/ (LastStep \in {20,21,23,24}
                \/ (LastStep = 12 /\ (AfterWrite \/ NoPublication \/ c.matched.height = 42))
                \/ (LastStep = 19 /\ SecondExec))
               /\ Next /\ CheckOnExec
               /\ IF s'.launch = "written" THEN Sample(18,3) ELSE Sample(18,1)
            \/ (~AfterWrite \/ LastStep = 19) /\ Next /\ StartWithKey /\ Sample(14,4)
            \/ ObserveVote
            \/ ObserveProposal
            \/ ObserveCommit
            \/ ObserveReplay
            \/ ObserveExit
            \/ ObserveCheckpoint
TraceNext == AdmissionNext /\ Compatible'
Report ==
    IF Complete /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
========================================================================
