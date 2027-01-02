--------------------------- MODULE StartTrace ---------------------------
EXTENDS Etna, TLC, TraceData
VARIABLES history, mode

\* EL backfill, inclusion and finality are inputs between try_start attempts.
\* At the original switch, also observe trust after InitChain.
Cases == <<"origin","one","two","three","shallow","between","ahead",
           "noState","shortHistory","wrongImport","capable","unretained","origin","conflict">>
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit ==
    /\ Init /\ mode \in 11..24 /\ cfg.join = Cases[mode - 10]
    /\ AtTip = (mode \notin {21,22})
    /\ (mode = 23) = (cfg.fault = "originComet")
    /\ history = <<>> /\ Compatible
Complete == IF AtGenesis THEN Trusted \/ c.revoked
            ELSE IF mode = 24 THEN boot.stage = "inspect"
            ELSE boot.stage \in {"genesis","inspect","exit"}
Relative(h) == IF h = 0 THEN 0 ELSE h - InitialStart
Result == CASE boot.stage = "genesis" -> 1
            [] boot.stage = "inspect" -> 2
            [] boot.stage = "backfill" -> 3
            [] boot.stage = "awaitL1" -> 4
            [] boot.stage = "exit" -> 5
TraceNext ==
    /\ ~Complete /\ Next /\ UNCHANGED mode
    /\ \/ /\ Start \/ RetryImport
          \* A waiting poll may stutter. Keep it separate from L1 progress.
          /\ UNCHANGED <<c, inbox>>
          /\ boot.stage = "awaitL1" =>
               \/ Len(history) = 1 /\ Frontier = boot.head /\ c.final.height < boot.head
               \/ Len(history) = 2 /\ c.final.height = boot.head
          /\ history' = Append(history, <<mode, Len(history)+1, Relative(boot.head),
                          Relative(c.final.height), Result', Relative(boot'.prefix),
                          Relative(boot'.published)>>)
       \/ (SyncEL \/ GenesisReplay \/ FinishJoin) /\ UNCHANGED history
       \/ /\ mode = 17 /\ boot.stage = "awaitL1" /\ UNCHANGED history
          /\ \/ Len(history) = 1 /\ Include
             \/ Len(history) = 2 /\ FinalizeLanding
       \/ AtGenesis /\ s.phase = "checking" /\ ReadRecord /\ ~c'.waitedForRecord
          /\ history' = Append(history, <<mode, 2, Relative(boot.head), Relative(c.final.height),
                          IF Trusted' THEN 6 ELSE 7, Relative(Applied'), Relative(boot'.published)>>)
    /\ Compatible'
Report ==
    IF Complete /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
=========================================================================
