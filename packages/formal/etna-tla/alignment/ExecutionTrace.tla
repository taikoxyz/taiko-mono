-------------------------- MODULE ExecutionTrace --------------------------
EXTENDS Etna, TLC, TraceData
VARIABLES history, mode

\* Only the cache, canonical child and transient replies are inputs.
\* The client decides which methods to call and when to return.
Replies == <<"forkSync","payloadSync","payloadError","forkError">>
Plans == << <<>>, <<>>, <<1>>, <<1,1>>, <<2>>, <<3>>, <<1,2>>, <<1,3>>,
            <<4>>, <<4>>, <<4>>, <<4,1>>, <<3,4>>, <<1,4>> >>
Plan == Plans[mode]
Cold == mode \in {2,5,6,13}
Child == CASE mode = 10 -> 1 [] mode = 11 -> 2 [] OTHER -> 0
Answer == <<"missing","other","same">>[Child + 1]
Reply(i) == IF i <= Len(Plan) THEN Plan[i] ELSE 0
ParentAnswers == <<"held","unavailable","missing","different","delayed">>
Resumable == <<"oneBehind","pruned","twoBehind","restored","empty","unavailable">>
Profiles == IF Scenario = "ParentReplay" THEN Resumable ELSE Append(Resumable,"different")
LostProfiles(answer) == [i \in DOMAIN Profiles |-> <<answer,i>>]
ParentCases ==
    (IF Scenario = "ParentReplay" THEN <<>> ELSE << <<1,0>>, <<2,0>>, <<4,0>> >>)
    \o LostProfiles(3) \o LostProfiles(5)
Setup ==
    IF ParentRecovery THEN <<mode,0,ParentCases[mode][1],ParentCases[mode][2],0,0,0,0,0>>
    ELSE <<mode,0,IF Cold THEN 1 ELSE 0,Child,Reply(1),Reply(2),0,0,0>>
FollowsPlan ==
    /\ Engine.cold = Cold
    /\ Engine.probe \in {"none",Answer}
    /\ Len(Engine.faults) <= Len(Plan)
    /\ \A i \in 1..Len(Engine.faults) : Engine.faults[i] = Replies[Plan[i]]
    /\ ExecutionReady => Len(Engine.faults) = Len(Plan)

Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit ==
    /\ Init /\ history = <<>> /\ Compatible
    /\ CASE ReplayRestart -> mode \in 1..12
          [] ParentRecovery -> mode \in DOMAIN ParentCases /\ cfg.parent = ParentAnswers[ParentCases[mode][1]]
          [] OTHER -> mode \in DOMAIN Plans
Complete ==
    IF ParentReplay THEN Redo.stage = "checked"
    ELSE Applied = 45 \/ Resume.stage \in {"aligned","blocked"}
Call ==
    CASE Engine.stage = "payload" -> <<mode,1,Decided,0,0,0,0,0,0>>
      [] Engine.stage = "forkchoice" ->
           <<mode,2,Decided,IF Trusted THEN Decided ELSE 0,c.cuts[4].height,0,0,0,0>>
      [] Engine.stage = "parent" -> <<mode,3,Applied,0,0,0,0,0,0>>
      [] Engine.stage = "canonical" -> <<mode,3,Decided,0,0,0,0,0,0>>
ExecutionBoundary(event) ==
    history' = Append(history, <<mode,event,0,0,0,Applied',Applied',
                                 IF Pending45' THEN 45 ELSE 0,IF ParentRecovery THEN 0 ELSE ExecutionHead'>>)

\* The last field in ParentRecovery is persisted fatal evidence.
\* A header call and the error it returns are two observations of one step.
Result(event) ==
    <<mode,event,IF event = 6 THEN Applied ELSE 0,0,0,Resume'.reported,Applied',
      IF Pending45' THEN 45 ELSE 0,IF Resume'.fatal THEN 1 ELSE 0>>
StartupCall ==
    CASE Resume.stage = "head" -> <<mode,9,0,0,0,0,0,0,0>>
      [] Resume.stage = "sync" -> <<mode,2,Applied,0,0,0,0,0,0>>
      [] Resume.stage = "header" -> <<mode,3,Resume.scan,0,0,0,0,0,0>>
      [] Resume.stage = "state" -> <<mode,10,Resume.scan,0,0,0,0,0,0>>
StartupStep ==
    /\ Resume' # Resume
    /\ CASE Resume.stage = "lost" ->
                 Resume'.layout = Profiles[ParentCases[mode][2]] /\ UNCHANGED history
          [] Resume.stage = "fatal" -> history' = Append(history, Result(8))
          [] OTHER ->
               LET calls == Append(history, StartupCall) IN
                 history' = CASE Resume'.stage = "fatal" -> Append(calls, Result(7))
                              [] Resume'.stage = "aligned" -> Append(calls, Result(11))
                              [] OTHER -> calls
\* ParentReplay observes the ABCI call boundaries. The last two columns
\* sample Comet state and NBlocks only after HandshakeWithContext returns.
RedoRow(event,comet,n) ==
    <<mode,event,RedoHead',Applied',RedoPending',RedoFloor',comet,n>>
CutHeight == 43 + ((mode - 1) \div 4)
ReplayAfterCommit == ((mode - 1) \div 2) % 2
LoseTip == (mode - 1) % 2
RedoInputs ==
    IF ReplayRestart THEN <<mode,0,CutHeight,ReplayAfterCommit,LoseTip,0,0,0>>
    ELSE <<mode,0,ParentCases[mode][1],ParentCases[mode][2],0,0,0,0>>
HandshakeStep ==
    CASE ~ParentOffline /\ ParentOffline' ->
           history' = << RedoInputs,
                         <<mode,1,Applied',Applied',0,RedoFloor',0,Len(Engine.faults)-1>> >>
      [] Resume.stage = "lost" /\ Resume'.stage = "head" ->
           /\ IF ReplayRestart THEN TRUE ELSE Resume'.layout = Profiles[ParentCases[mode][2]]
           /\ UNCHANGED history
      [] Redo.stage = "running" /\ Redo'.stage = "stopped" ->
           /\ ReplayCut' = [height |-> CutHeight, after |-> ReplayAfterCommit = 1, lost |-> LoseTip = 1]
           \* Comet hasn't counted the interrupted call, even if the app committed.
           /\ history' = Append(history, RedoRow(7,44,Redo.executed - Redo.start - 1))
      [] Redo.stage \in {"idle","stopped"} /\ Redo'.stage = "running" ->
           history' = Append(history, RedoRow(2,0,0))
      [] RedoPending = 0 /\ RedoPending' # 0 -> history' = Append(history, RedoRow(3,0,0))
      [] RedoPending # 0 /\ RedoPending' = 0 -> history' = Append(history, RedoRow(4,0,0))
      [] Redo.stage = "running" /\ Redo'.stage = "saved" ->
           \* Comet counts a saved response at 45 even with no app calls.
           history' = Append(history, RedoRow(5,Applied',IF Redo.start = 45 THEN 1 ELSE Len(Redo.blocks)))
      [] Redo.stage = "saved" /\ Redo'.stage = "checked" ->
           history' = Append(history, RedoRow(6,Applied',Decided - RedoHead))
      [] OTHER -> UNCHANGED history
TraceNext ==
    /\ ~Complete /\ Next /\ UNCHANGED mode
    /\ CASE Decided < 45 -> ~c'.waitedForRecord /\ UNCHANGED history
          [] ParentReplay -> HandshakeStep
          [] ParentOffline -> StartupStep
          [] ParentOffline' ->
                history' = Append(Append(history, Call), Result(IF Resume'.fatal THEN 7 ELSE 6))
          [] ~ExecutionReady ->
                /\ Engine' # Engine
                \* The two scenarios have different mode domains.
                /\ IF ParentRecovery THEN TRUE ELSE FollowsPlan'
                /\ history' = Append(history, IF Engine.stage = "idle" THEN Setup ELSE Call)
          [] ~f.finalized45 -> Finalize45 /\ ExecutionBoundary(4)
          [] OTHER -> Commit45 /\ ExecutionBoundary(5)
    /\ Compatible'
Report ==
    IF Complete /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
===========================================================================
