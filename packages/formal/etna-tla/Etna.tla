------------------------------- MODULE Etna -------------------------------
EXTENDS Replay, StateSync, WalReplay, ParentReplaySteps
CONSTANT Scenario

\* Every scenario selects initial conditions for the same transition rules.
Fixture(b, result, mixed, last, ready) ==
    [b42 |-> b, outcome |-> result, b44 |-> last,
     h43 |-> IF mixed THEN [A |-> 1, B |-> 2] ELSE [A |-> 0, B |-> 3],
     elReady |-> ready, l1 |-> "confirmed", peerX |-> FALSE, sameAnchor |-> FALSE,
     limit |-> 4, base |-> 40, xHeight |-> 40, landTo |-> 0, batch |-> "none",
     fault |-> "none", exercise |-> "none", join |-> "off", wal |-> "off", parent |-> "held",
     keyRestart |-> "off", handover |-> "off", rotation |-> 0]
Solo == Fixture(0, "valid", FALSE, 0, TRUE)
Missing == {"lag","unreachable","timeout"}
FullNodeInputs ==
    {[Fixture(3, "valid", FALSE, 0, TRUE) EXCEPT !.exercise = "fullNodeResume",
      !.base = cut, !.xHeight = cut, !.peerX = TRUE, !.landTo = 43] : cut \in 40..41}
Inputs ==
    CASE Scenario = "FullNodeResume" -> FullNodeInputs
      [] Scenario = "JoinRefresh" ->
           {[Solo EXCEPT !.exercise = "joinRefresh", !.join = "linked",
                         !.base = h, !.xHeight = h, !.limit = 10] : h \in {39,41}}
      [] Scenario = "HaltedJoin" ->
           {[Solo EXCEPT !.exercise = "haltedJoin", !.join = mode, !.base = 41,
                    !.xHeight = 41, !.limit = tip] :
                  <<mode,tip>> \in {<<"one",1>>,<<"two",2>>,<<"three",3>>,<<"tip",10>>,
                                   <<"empty",10>>,<<"shallow",10>>,<<"between",10>>,<<"linked",10>>}}
      [] Scenario = "ProposalWait" ->
           {Fixture(b, r, b > 0, 0, TRUE) :
                 b \in {0,2,3}, r \in Transient \cup {"invalid"}}
           \cup {[Fixture(b, "valid", b > 0, 0, TRUE) EXCEPT !.l1 = "lag"] : b \in {0,2,3}}
      [] Scenario = "RosterWait" ->
           \* One full store supplies all three committees. A remains
           \* eligible at 43 even when B can decide without its vote.
           {[Fixture(b, "syncing", TRUE, b, TRUE) EXCEPT !.h43.B = b] : b \in {2,3}}
      [] Scenario = "RosterLimit" ->
           \* B can decide alone. One landing of the original prefix can
           \* give a fresh proposal one more height beyond the parent.
           {[Fixture(3, "syncing", TRUE, 3, TRUE) EXCEPT !.h43.B = 3, !.landTo = 41]}
      [] Scenario = "RosterProgress" ->
           {[Fixture(3, "syncing", TRUE, 3, TRUE) EXCEPT !.h43.B = 3, !.landTo = 42,
                                                        !.exercise = "roster"]}
      [] Scenario = "FallbackKeys" ->
           {[Fixture(b, "valid", FALSE, 0, TRUE) EXCEPT
                !.exercise = source, !.peerX = TRUE, !.l1 = reply] :
               source \in {"fallback","candidate"}, <<b,reply>> \in
                  {<<2,"confirmed">>, <<3,"confirmed">>, <<3,"lag">>}}
           \cup {[Fixture(3, "valid", FALSE, 0, TRUE) EXCEPT
                    !.exercise = "candidate", !.peerX = TRUE, !.l1 = "lag", !.keyRestart = when] :
                  when \in {"cache","pending","disk"}}
      [] Scenario = "FallbackHandover" ->
           {[Fixture(3, "valid", FALSE, 0, TRUE) EXCEPT
                !.exercise = "candidate", !.peerX = TRUE, !.l1 = "lag", !.limit = 5,
                !.keyRestart = IF path = "stored" THEN "disk" ELSE "pending",
                !.handover = path] : path \in {"local","peer","cold","stored"}}
      [] Scenario \in {"CommitteeRotation","SnapshotBoundary","SnapshotReplay","SnapshotRelease"} ->
           LET checkpoint == IF Scenario = "CommitteeRotation" THEN 40 ELSE 41
           IN {[Fixture(3, "valid", FALSE, 0, TRUE) EXCEPT
                !.base = checkpoint, !.xHeight = checkpoint,
                !.landTo = IF mode >= 7 THEN 43 ELSE 0,
                !.exercise = "candidate", !.peerX = TRUE, !.l1 = "lag", !.limit = 12,
                !.keyRestart = "disk", !.handover = "stored", !.rotation = mode] :
                  mode \in (CASE Scenario = "CommitteeRotation" -> 1..6
                              [] Scenario = "SnapshotBoundary" -> 7..10
                              [] Scenario = "SnapshotReplay" -> 11..18
                              [] OTHER -> 19..26)}
      [] Scenario \in {"StakeSwitch","SeatTurnover","SeatRefresh","MissRelease","MissReturn",
                       "MissEligibility","MissRetry"} ->
           {[Fixture(3, "valid", FALSE, 0, TRUE) EXCEPT
                !.base = 41, !.xHeight = 41, !.landTo = IF mode \in {27,28,39,40} THEN 45 ELSE 49,
                !.peerX = TRUE, !.limit = 12, !.handover = "ready", !.rotation = mode] :
                mode \in (CASE Scenario = "StakeSwitch" -> 27..28
                            [] Scenario = "SeatTurnover" -> 29..31
                            [] Scenario = "SeatRefresh" -> 32..34
                            [] Scenario = "MissRelease" -> 35..36
                            [] Scenario = "MissReturn" -> 37..38
                            [] Scenario = "MissEligibility" -> 39..40 [] OTHER -> 41..44)}
      [] Scenario = "FinalizeHandover" ->
           {Fixture(0, "valid", FALSE, b, FALSE) : b \in {0,2,3}}
      [] Scenario = "ConsensusLifecycle" ->
           {Fixture(0, "syncing", FALSE, 0, FALSE)}
      [] Scenario = "Anchor" ->
           {[Fixture(3, "valid", FALSE, 0, ready) EXCEPT
               !.l1 = reason, !.peerX = seen, !.sameAnchor = TRUE] :
               reason \in Missing, seen \in BOOLEAN, ready \in BOOLEAN}
           \cup {[Fixture(2, "valid", TRUE, 0, TRUE) EXCEPT
                   !.l1 = reason, !.peerX = TRUE] : reason \in Missing}
      [] Scenario = "Checkpoint" ->
           {[Solo EXCEPT !.xHeight = 41],
            [Solo EXCEPT !.exercise = "checkpointVote", !.xHeight = 41],
            [Solo EXCEPT !.exercise = "checkpointVote", !.xHeight = 42],
            [Solo EXCEPT !.exercise = "checkpointVote", !.xHeight = 41, !.fault = "anchorEL"]}
           \cup {[Fixture(0, "valid", FALSE, 0, ready) EXCEPT
                    !.landTo = 42, !.fault = issue] :
                    ready \in BOOLEAN, issue \in {"none","latestEL","recordEL","comet","recordPin"}}
      [] Scenario = "Backpressure" ->
           {[Solo EXCEPT !.limit = 1, !.base = 41, !.xHeight = 41, !.landTo = 43],
            [Solo EXCEPT !.limit = 1, !.landTo = 43],
            [Solo EXCEPT !.limit = 2, !.landTo = 43],
            [Solo EXCEPT !.limit = 2, !.xHeight = 41, !.landTo = 43],
            [Fixture(0, "syncing", FALSE, 0, FALSE) EXCEPT !.limit = 2, !.landTo = 43]}
      [] Scenario = "SignerRestart" ->
           {[Fixture(0, "valid", FALSE, 0, FALSE) EXCEPT
               !.exercise = "restart", !.landTo = 42],
            [Fixture(0, "valid", FALSE, 3, TRUE) EXCEPT !.exercise = "restart"],
            [Solo EXCEPT !.exercise = "restart", !.fault = "restartComet"]}
      [] Scenario = "StoreRestore" ->
           {[Fixture(3, "valid", FALSE, 3, TRUE) EXCEPT !.exercise = "restore", !.peerX = TRUE]}
      [] Scenario = "Admission" ->
           {[Fixture(3, "valid", FALSE, 3, TRUE) EXCEPT
               !.exercise = "admission", !.peerX = TRUE, !.landTo = 42]}
      [] Scenario = "FirstVote" ->
           {[Fixture(3, "valid", FALSE, 0, TRUE) EXCEPT
               !.exercise = "firstVote", !.peerX = TRUE, !.landTo = 42]}
      [] Scenario = "GenerationExit" ->
           {[Fixture(3, "valid", FALSE, 0, TRUE) EXCEPT !.exercise = "exit", !.peerX = TRUE]}
      [] Scenario \in {"CheckpointExit","ShutdownRace"} ->
           {[Fixture(3, "valid", FALSE, 0, TRUE) EXCEPT
               !.exercise = IF Scenario = "ShutdownRace" THEN "shutdownRace" ELSE "checkpointExit",
               !.peerX = TRUE, !.landTo = 42, !.fault = "landedComet"]}
      [] Scenario = "ProposalRefresh" ->
           {[Fixture(3, "valid", FALSE, 0, TRUE) EXCEPT
               !.exercise = "refresh", !.peerX = TRUE, !.landTo = h] : h \in {40,42}}
      [] Scenario = "ParentRecovery" ->
           {[Fixture(3, "valid", FALSE, 0, TRUE) EXCEPT !.exercise = "parent",
               !.parent = reply, !.peerX = TRUE, !.landTo = 42] :
               reply \in {"held","unavailable","missing","different","delayed"}}
      [] Scenario = "ParentReplay" ->
           {[Fixture(3, "valid", FALSE, 0, TRUE) EXCEPT !.exercise = "parentReplay",
               !.parent = reply, !.peerX = TRUE, !.landTo = 42] : reply \in {"missing","delayed"}}
      [] Scenario = "ReplayRestart" ->
           {[Fixture(3, "valid", FALSE, 0, TRUE) EXCEPT !.exercise = "replayRestart",
               !.parent = "missing", !.peerX = TRUE, !.landTo = 42]}
      [] Scenario \in {"CommitRefresh","CommitReplay","CommitStorage","ExecutionRetry"} ->
           {[Fixture(3, "valid", FALSE, 0, TRUE) EXCEPT
               !.exercise = CASE Scenario = "CommitReplay" -> "replay"
                              [] Scenario = "CommitStorage" -> "storage"
                              [] Scenario = "ExecutionRetry" -> "execution" [] OTHER -> "commit",
               !.peerX = TRUE, !.landTo = 42]}
      [] Scenario = "WalReplay" ->
           {[Fixture(0, "valid", FALSE, b, TRUE) EXCEPT !.exercise = "wal", !.wal = marker] :
               b \in {2,3}, marker \in {"retained","missing"}}
      [] Scenario = "RecoveryGeneration" ->
           {[Solo EXCEPT !.exercise = "generation", !.base = 41, !.xHeight = 41,
                          !.fault = issue] : issue \in {"none","startEL","startComet"}}
      [] Scenario = "Settlement" ->
           {[Solo EXCEPT !.base = 41, !.xHeight = 41, !.batch = "overlap"]}
      [] Scenario = "ProposerRestore" ->
           {[Fixture(3, "valid", FALSE, b, TRUE) EXCEPT
               !.base = 41, !.xHeight = 41, !.peerX = TRUE, !.landTo = 43,
               !.limit = 20, !.join = mode] :
                mode \in {"fixedRPC","legacyRPC"}, b \in {2,3}}
      [] Scenario = "StateSync" ->
           {[Fixture(3, "valid", FALSE, 0, TRUE) EXCEPT
               !.base = 41, !.xHeight = 41, !.peerX = TRUE, !.landTo = 43,
               !.limit = 20, !.join = mode] :
                mode \in {"wrongImport","shortHistory","badGenesis","foreignGeneration",
                          "unretained","retry","badRPC","capable","fenced"}}
           \* No peer has a block above 41. Vary the generation start, EL
           \* import and latest landing independently of the joining node.
           \cup {[Solo EXCEPT !.exercise = "stalled", !.join = mode,
                    !.base = IF mode = "ahead" THEN 40 ELSE 41,
                    !.landTo = IF mode = "ahead" THEN 41 ELSE 0,
                    !.xHeight = IF mode = "ahead" THEN 40 ELSE 41, !.limit = 20] :
                    mode \in {"tip","origin","one","two","three","shallow","between",
                               "ahead","noState","shortHistory","wrongImport","conflict"}}
           \cup {[Solo EXCEPT !.exercise = "stalled", !.join = "origin", !.base = 41,
                    !.xHeight = 41, !.limit = 20, !.fault = "originComet"]}
           \* A match at 41 can admit A before the conflicting record at 42.
           \cup {[Fixture(3, "valid", FALSE, 0, TRUE) EXCEPT
                    !.base = 41, !.xHeight = 41, !.peerX = TRUE, !.landTo = 42,
                    !.limit = 20, !.join = "laterConflict", !.fault = "comet"]}
           \* Keep the target fixed while B alone commits the fenced height.
           \cup {[Fixture(3, "valid", FALSE, 3, TRUE) EXCEPT
                    !.base = 41, !.xHeight = 41, !.peerX = TRUE,
                    !.limit = 20, !.join = "fenced"]}
      [] Scenario = "RecoveryRace" ->
           {[Solo EXCEPT !.base = 41, !.xHeight = 41, !.batch = "race"]}

Init ==
    /\ cfg \in Inputs /\ view = InitialView /\ boot = NewBoot /\ w = NewWal
    /\ IF SixNodes THEN StakeInit
       ELSE IF FirstVote THEN FirstVoteInit
       ELSE IF Joining \/ FullNodeResume \/ cfg.exercise = "restore" \/ Admission THEN SyncInit
       ELSE /\ s = NewSigner /\ p = NewProposal /\ chain = <<>>
            /\ f = NewFinalization /\ c = NewCheckpoint
    /\ inbox = InitialInbox /\ jobs = InitialJobs

LocalWork ==
    /\ UNCHANGED <<cfg, view, inbox, jobs>>
    /\ \/ BootWork /\ UNCHANGED <<p, chain, f, c, s, w>>
       \/ /\ UNCHANGED boot
          /\ \/ ~Joining /\ ProposalWork /\ UNCHANGED <<f, s, w>> /\ Track
             \/ Poll42 /\ UNCHANGED <<p, chain, f, s, w>>
             \/ CheckpointWorker /\ UNCHANGED <<p, chain, f, w>>
             \/ FinalizeWork /\ UNCHANGED p /\ Track /\ RecordVote /\ TrackLock
             \/ ParentWork /\ UNCHANGED <<p,chain,c,w>>
             \/ RedoWork /\ UNCHANGED <<p,chain,c,s,w>>
             \/ ReplayWork /\ UNCHANGED <<p,chain,w>>
             \/ StorageWork /\ UNCHANGED <<p,chain,s,c,w>>
             \/ Adopt /\ UNCHANGED <<p, chain, f, s, w>>
             \/ (FinishJoin \/ Activate \/ LauncherWork \/ PersistPrecommit
                 \/ ((~CheckpointExit \/ c.final.height = 40)
                     /\ (SignProposal45 \/ Process45 \/ FirstPrevote \/ Precommit45))
                 \/ (LocalVoteWindow /\ (FirstPrevote \/ Precommit45))
                 \* The exit fixtures supply a responsive timer and L1
                 \* after startup, making the worker check fair internal work.
                 \/ (GenerationExit /\ (s.phase = "live" \/ Reopened) /\ Discover))
                /\ UNCHANGED <<p, chain, f, c, w>>
             \/ WalWork /\ UNCHANGED <<p, chain, f, c, s>>
             \/ DecideOne /\ UNCHANGED <<p, f, s, w>> /\ Track
Internal ==
    \/ LocalWork
    \* The fixture supplies one completed landing before the requested exec.
    \/ ScheduledLanding /\ Include /\ UNCHANGED <<cfg, p, chain, f, view, s, boot, w>>
External ==
    /\ UNCHANGED cfg
    /\ \/ BootInput /\ UNCHANGED <<p, chain, f, view, c, s, inbox, jobs, w>>
       \/ JoinPoll /\ UNCHANGED <<p, chain, f, view, s, inbox, jobs, w>>
       \/ (ReopenTip \/ ResumeJoin) /\ UNCHANGED <<p, chain, f, view, s, inbox, jobs, w>>
       \/ ~ScheduledLanding /\ SettlementWork /\ UNCHANGED <<p, chain, f, view, s, boot, w>>
       \/ ~Joining /\ ~Admission /\ Install /\ UNCHANGED <<inbox, jobs, boot, w>>
       \/ Restart /\ ForgetLock /\ ForgetBuild /\ UNCHANGED <<p, chain, view, inbox, jobs, boot>>
       \/ HandoverDecision /\ Track /\ UNCHANGED <<p, f, view, s, inbox, jobs, boot, w>>
       \/ Reopen45 /\ UNCHANGED <<p,chain,view,inbox,jobs,boot,w>>
       \/ /\ s.phase \notin {"halted","retired","invalid"}
          /\ UNCHANGED <<inbox, jobs, boot, chain, w>>
          /\ \/ (Restore \/ Queue) /\ UNCHANGED <<f, view, c, s>>
             \/ (RestoreEL \/ ReceiveList \/ RetryInherited \/ Supply45) /\ UNCHANGED <<p, view, c, s>>
             \/ p.stage # "checking" /\ Observe /\ UNCHANGED <<p, f, c, s>>
             \* Admission polls read the current finalized view. observe_latest
             \* detects supersession before updating the target or reading slot 257.
             \/ /\ ~CheckpointVote /\ (~Admission \/ inbox.generation = s.domain)
                /\ ~ScheduledLanding \/ c.included.height = 40
                /\ FinalizeLanding \/ ReadRecord
                /\ UNCHANGED <<p, f, view, s>>
             \/ (RetryVote \/ Discover \/ NoticeRecovery) /\ UNCHANGED <<p, f, view, c>>
Terminal ==
    \/ AtTip /\ s.phase \in {"live","full"}
    \/ FullNodeResume /\ Applied = 43
    \/ BootStopped \/ RoundShort \/ (WalShort /\ w.peers = "nil")
    \/ s.phase \in {"retired","halted","invalid"}
    \/ s.phase = "checking" /\ Applied = 43 /\ cfg.b44 = 0
       /\ (s.stores = "uncertain" \/ (s.stores = "rebuilt" /\ Saved > 0))
    \/ Applied >= 44 \/ (f.gate = "halted" /\ Decided = 43)
    \/ CheckpointVote /\ BallotDone
    \/ AtStart /\ c.revoked /\ Applied = 41
    \/ c.revoked /\ Applied = 43 /\ Decided = 43 /\ f.precommits[44] = {}
Next == Internal \/ External \/ (Terminal /\ UNCHANGED vars)

\* Conditional reachability after a clean reopen. Count the missing
\* commits and the remaining finality, replay, timer and matching work.
\* A decreasing step must exist without relying on another restart.
ResumeDistance ==
    (Decided - Applied)
    + (IF c.final = c.included THEN 0 ELSE 1)
    + (IF s.phase = "full" THEN 0 ELSE 1)
    + (IF boot.paused THEN 1 ELSE 0)
    + (IF boot.observed = c.included /\ Trusted THEN 0 ELSE 1)
CanFinishResume ==
    JoinRefresh /\ boot.resumeAt # 0 =>
        /\ Applied <= Decided
        /\ ResumeDistance = 0 \/ ENABLED (Next /\ UNCHANGED boot.oddResume /\ ResumeDistance' < ResumeDistance)

\* This assumption concerns the replies offered to an eligible poll.
\* The comparison and trust decision still come from the shared model.
CompletePoll ==
    /\ JoinRefresh /\ boot.root # EmptyRoot /\ ~c.revoked
    /\ PollWith(c.final, TRUE)
    /\ UNCHANGED <<cfg,p,chain,f,view,s,inbox,jobs,w>>
ResumeInputs ==
    /\ <>(boot.resumeAt # 0)
    /\ <>[]boot.oddResume \/ <>[](~boot.oddResume)
    /\ <>(c.final = c.included)
    /\ []<>(~boot.paused)
    /\ SF_vars(CompletePoll)
AtLatest ==
    /\ s.phase = "full" /\ Applied = Decided
    /\ boot.observed = c.included /\ Trusted
ResumeProgress == ResumeInputs => <>[]AtLatest

\* Internal steps are finite and one-way. A permanently missing external
\* response is allowed. Only continuously enabled internal work is fair.
Spec == Init /\ [][Next]_vars /\ WF_vars(Internal)

\* Permissionless submission need not happen. In every waiting state it
\* must remain possible, with success exactly until overtaken or recovered.
CanSubmit ==
    jobs.saved # <<>> /\ jobs.result = "pending" =>
       ENABLED (External /\ jobs'.test = "original" /\
                (jobs'.result = "ok" <=> Frontier < jobs.saved[1].tip.height
                                         /\ inbox.generation = 0))

Safety == CanSubmit /\ ProposalSafety /\ FinalSafety /\ AnchorSafety /\ CheckpointSafety
          /\ SignerSafety /\ RecoverySafety /\ SettlementSafety /\ BootSafety /\ WalSafety /\ ReplaySafety
          /\ StorageSafety /\ EngineSafety /\ ParentSafety /\ RedoSafety
Order == [][RecoveryOrder /\ SignerOrder /\ SettlementOrder /\ BootOrder /\ WalOrder
            /\ ReplayOrder /\ StorageOrder /\ EngineOrder /\ ParentOrder /\ RedoOrder /\ UNCHANGED cfg]_vars
Progress ==
    /\ (p.stage = "checking" /\ WaitForProposal) ~> (p.stage = "waiting")
    /\ (cfg.b42 = 3) ~> (Decision = IF cfg.peerX THEN "X" ELSE "Y")
    /\ CheckpointVote ~> BallotDone
    /\ (~AtTip /\ ~CheckpointVote /\ (~WaitForProposal \/ p.stage = "ready") /\ Trusted
        /\ c.final.height + cfg.limit >= 42)
         ~> Learned
    /\ (Decision # "none" /\ cfg.h43.B = 3 /\ c.final.height + cfg.limit >= 43)
         ~> (Decided >= 43)
    /\ (Learned /\ cfg.b44 = 3 /\ ~WalMode) ~> (Decided >= 44)
    \* No fairness on inclusion, finality or the trust worker. Each
    \* usable finalized checkpoint allows another internal round.
    /\ \A h \in 45..46 : (RosterRun /\ Applied = h-1 /\ Within(h,c.final)) ~> (Applied >= h)
    /\ \A h \in 43..44 : Sufficient(h, f.precommits[h]) ~> (Decided >= h)
    /\ Learned ~> (f.gate # "unchecked")
    /\ (Learned /\ WitnessAt42 /\ view.at101 = "other") ~> (f.gate = "halted")
    /\ (Learned /\ (~WitnessAt42 \/ (view.finalized >= 101 /\ view.at101 = "h101")))
         ~> (f.gate = "confirmed")
    /\ (f.gate = "confirmed" /\ f.ready /\ cfg.landTo = 0 /\ cfg.exercise = "none")
         ~> (Applied = 44)
    /\ (KeyScenario /\ f.gate = "confirmed") ~> (f.selection # "idle")
    \* B can decide 43 alone. A may restart during voting at 44, after
    \* which admission depends on an independent external trust read.
    /\ (KeyScenario /\ (p.prefetched \/ f.selection = "available" \/
                        (f.gate = "confirmed" /\ cfg.exercise = "candidate"))) ~> (Applied >= 43)
    /\ (ColdCandidate /\ Applied = 43 /\ s.phase = "live" /\ Decided = 43) ~> (f.build44 # "none")
    /\ (f.build44 = "lost" /\ Decided = 43 /\ Trusted) ~> (f.build44 = "empty")
    /\ (f.write44 = "replay") ~> (f.write44 = "pending")
    /\ (KeyScenario /\ Applied = 43 /\ CanBuild44) ~> (Applied = 44 \/ s.phase # "live")
    /\ (Recovered /\ Trusted) ~> (Applied = 44)
    \* TLC expands this temporal quantifier before choosing an initial state.
    /\ RotationProgress(CASE Scenario \in {"SeatTurnover","SeatRefresh","MissRelease","MissReturn",
                                         "MissRetry"} -> 60
                          [] Scenario \in {"StakeSwitch","MissEligibility"} -> 56 [] OTHER -> 54)
    /\ HandoverProgress /\ CheckpointProgress /\ SignerProgress
    /\ BootProgress /\ WalProgress /\ ReplayProgress
    /\ StorageProgress /\ EngineProgress /\ ParentProgress /\ RedoProgress

\* Negate one target per run. The normal run checks all properties above.
NoCachedExecution == ~(Applied = 45 /\ ~Engine.cold /\ Engine.faults = <<>>)
NoColdExecution == ~(Applied = 45 /\ Engine.cold /\ Engine.faults = <<>>)
NoDoubleResend == ~(Applied = 45 /\ Engine.faults = <<"forkSync","forkSync">>)
NoParentRead == ~(Engine.stage = "parent" /\ Engine.faults = <<"forkSync","payloadSync">>)
NoPayloadRetry == ~(Engine.stage = "payload" /\ Engine.faults = <<"payloadError">>)
NoOtherHeadRetry == ~(Engine.stage = "forkchoice" /\ Engine.probe = "other")
NoCanonicalCompletion == ~(Applied = 45 /\ Engine.stage = "confirmed")
NoMixedRetry == ~(Applied = 45 /\ Engine.faults = <<"payloadError","forkError">>)
CanPrevoteBlock == ENABLED (Internal /\ s'.vote45 = "block")
NoPendingPrevote == ~(s.vote45 = "none" /\ c.final.height = 42 /\ ~Matched /\ CanPrevoteBlock)
NoMatchedPrevote == ~(s.vote45 = "none" /\ c.matched.height = 42 /\ CanPrevoteBlock)
NoCachedPrevote == ~(s.vote45 = "none" /\ c.final.height = 40 /\ CanPrevoteBlock)
NoLimitNil == ~(s.vote45 = "nil" /\ s.prepare45 = "back_pressure")
NoGenerationNil == ~(s.vote45 = "nil" /\ s.prepare45 = "superseded")
NoHaltBeforeVote == ~(s.launch = "installed" /\ s.phase = "halted" /\ s.prepare45 = "none")
NoExitBeforeVote == ~(s.launch = "exited" /\ s.prepare45 = "none")
NoExitAfterPrevote == ~(s.launch = "exited" /\ s.vote45 = "nil" /\ s.precommit45 = "none")
NoExitAfterPrecommit == ~(s.launch = "exited" /\ s.precommit45 = "nil")
NoReopenBeforeProposal == ~(s.evidence = "blocked" /\ s.prepare45 = "none")
NoReopenAfterProposal == ~(s.evidence = "blocked" /\ s.prepare45 = "envelope" /\ s.verdict45 = "none")
NoReopenAfterAccept == ~(s.evidence = "blocked" /\ s.verdict45 = "accept" /\ s.vote45 = "none")
NoReopenAfterPrevote == ~(s.evidence = "blocked" /\ s.vote45 = "block" /\ s.precommit45 = "none")
NoReopenAfterPrecommit == ~(s.evidence = "blocked" /\ s.precommit45 = "block")
NoReopenAfterReadMiss == ~(s.evidence = "blocked" /\ c.waitedForRecord)
NoExitWins == ~(s.evidence = "blocked" /\ s.atHalt = "accepted" /\ s.vote45 = "none")
NoClosingPrevote == ~(s.evidence = "blocked" /\ s.atHalt = "accepted"
                      /\ s.vote45 = "block" /\ s.precommit45 = "none")
NoClosingPrecommit == ~(s.evidence = "blocked" /\ s.atHalt = "prevote" /\ s.precommit45 = "block")
NoBothClosingVotes == ~(s.evidence = "blocked" /\ s.atHalt = "accepted" /\ s.precommit45 = "block")
NoPressurePrecommit == ~(s.prepare45 = "back_pressure" /\ s.precommit45 = "nil")
NoPlaceholderExit == ~(s.launch = "exited" /\ s.prepare45 = "superseded" /\ s.verdict45 = "none")
NoRejectedExit == ~(s.launch = "exited" /\ s.verdict45 = "reject" /\ s.vote45 = "none")
NoEnvelopeExit == ~(s.launch = "exited" /\ s.prepare45 = "envelope" /\ s.verdict45 = "none")
NoAcceptedExit == ~(s.launch = "exited" /\ s.verdict45 = "accept" /\ s.vote45 = "none")
NoLateJudgment == ~(inbox.generation = 1 /\ ENABLED (Internal /\ Process45 /\ s'.verdict45 = "accept"))
NoRecoveryAfterAccept == ~(s.verdict45 = "accept" /\ ENABLED (External /\ Recover))
NoBlockVoteExit == ~(s.launch = "exited" /\ s.vote45 = "block")
NoSignedExit == ~(s.launch = "exited" /\ s.precommit45 = "block" /\ Decided = 44)
NoDecidedExit == ~(s.launch = "exited" /\ Decided = 45 /\ ~f.finalized45)
NoPendingExit == ~(s.launch = "exited" /\ f.finalized45 /\ Applied = 44)
NoDurableExit == ~(s.launch = "exited" /\ Applied = 45)
NoLatePrecommit == ~(inbox.generation = 1 /\ s.vote45 = "block" /\ ENABLED (Internal /\ Precommit45))
NoLateCommit == ~(inbox.generation = 1 /\ ENABLED (Internal /\ Commit45))
NoStaleSubmission == ~(s.launch = "exited" /\ jobs.result = "proof" /\ Frontier = 42)
NoCommitWins == ~(jobs.auth = "moved" /\ jobs.result = "ok" /\ Frontier = 45)
NoColdReplay == ~(s.replay.path = "live" /\ s.replay.stage = "done" /\ Trusted)
NoSavedReplay == ~(s.replay.path = "saved" /\ s.replay.stage = "done" /\ Trusted)
NoPollBeforeHandshake == ~(s.replay.stage = "open" /\ s.phase = "halted" /\ Applied = 44)
NoPollDuringReplay == ~(s.replay.stage = "response" /\ s.launch = "exited" /\ Applied = 44)
NoPollAfterReplay == ~(s.replay.path = "live" /\ s.replay.stage = "done" /\ s.launch = "exited")
NoEarlyKey == ~(s.replay.key /\ s.replay.stage = "started" /\ Applied = 44)
NoLateTrust == ~(s.replay.stage = "done" /\ ~s.replay.key /\ Trusted)
NoSavedHalt == ~(s.replay.path = "saved" /\ s.launch = "exited" /\ Applied = 45)
NoReplayRetry == ~(Reopened /\ c.waitedForRecord /\ Trusted /\ s.replay.stage = "done")
NoExecWait == ~(s.launch = "observer" /\ c.final.height = 42 /\ c.matched.height = 40)
NoExecRefreshed == ~(s.launch = "requested" /\ c.matched.height = 42
                     /\ ENABLED (Internal /\ s'.launch = "written"))
\* Exclude the simpler case where a running validator learns the target later.
NoPendingInstall == ~(s.launch = "written" /\ ~Matched
                      /\ ENABLED (Internal /\ s'.launch = "installed"))
NoUnseenLanding == ~(s.launch = "installed" /\ Frontier = 42 /\ c.final.height = 40)
NoUnseenGeneration == ~(s.launch = "installed" /\ s.phase = "live" /\ inbox.generation = 1)
NoHaltBeforeExec == ~(s.launch = "requested" /\ s.phase = "halted")
NoHaltAfterWrite == ~(s.launch = "written" /\ s.phase = "halted")
NoHaltAfterStart == ~(s.launch = "installed" /\ s.phase = "halted")
NoEarlyReturn      == ~(Applied = 42 /\ Decided = 42)
NoFallbackWait     == ~(cfg.b44 = 0 /\ ~f.ready /\ Decided = 43)
NoListThird == ~(cfg.b42 = 2 /\ p.stage = "waiting" /\ p.mail = "queued")
NoListLate == ~(p.late /\ p.prefetched /\ p.first.value = "X" /\ Applied = 44)
NoListCached == ~(p.prefetched /\ f.selection = "fallback" /\ Applied = 41)
NoListCold == ~(f.waited /\ f.selection = "waiting" /\ Decided = 43)
NoListResume == ~(f.selection = "fallback" /\ ~p.prefetched /\ Applied = 44)
NoListCandidate == ~(ColdCandidate /\ f.build44 = "empty" /\ Applied = 43)
NoListInherited == ~(ColdCandidate /\ f.build44 = "ready" /\ Applied = 44)
NoListPrefetch == ~(f.selection = "candidate" /\ p.prefetched /\ Applied = 44)
NoCacheLoss == ~(f.build44 = "lost" /\ ~Trusted /\ Decided = 43)
NoMissingListRecord == ~(KeyRestart /\ s.stores = "same" /\ c.waitedForRecord /\ ~Matched /\ c.final.pin = 101)
NoTrustedWait == ~(cfg.keyRestart = "cache" /\ s.stores = "same" /\ Trusted /\ f.build44 = "empty")
NoRefetchedPending == ~(cfg.keyRestart = "cache" /\ s.stores = "same" /\ f.write44 = "pending")
NoRefetchedCommit == ~(cfg.keyRestart = "cache" /\ s.stores = "same" /\ Applied = 44)
NoStoredUntrusted == ~(f.build44 = "stored" /\ s.stores = "same" /\ ~Trusted)
NoStoredTrusted == ~(cfg.keyRestart = "disk" /\ s.stores = "same" /\ s.phase = "live")
NoLostPendingList == ~(f.write44 = "replay" /\ ~Trusted)
NoTrustBeforeRedo == ~(f.write44 = "replay" /\ Trusted)
NoTrustDuringRedo == ~(f.write44 = "pending" /\ f.build44 = "lost" /\ Trusted)
NoColdListCommit == ~(Applied = 44 /\ f.build44 = "lost" /\ ~Trusted)
NoThirdWait        == ~(cfg.b44 = 2 /\ ~f.ready /\ Decided = 43 /\ f.votes[44] = {"B"})
NoMinorityProgress == ~(cfg.b44 = 3 /\ ~f.ready /\ Decided = 44)
NoLateRecovery     == ~(cfg.b44 = 0 /\ f.late /\ Applied = 44 /\ "A" \in f.votes[44])

NoLateWait      == ~(cfg.outcome = "timeout" /\ p.stage = "waiting" /\
                     p.mail = "queued" /\ Decision = "Y")
NoLateResume    == ~(cfg.outcome = "disconnect" /\ p.late /\ p.mail = "drained"
                     /\ Applied >= 42 /\ f.blocks[1] = "Y" /\ "A" \in f.votes[43])
NoLateProposal  == ~(p.late /\ p.mail = "drained" /\ f.received = "Y"
                     /\ p.retry = "Y" /\ ~Learned)
NoLateDirectApply == ~(p.late /\ p.mail = "drained" /\ p.retry = "none"
                       /\ Decision = "Y" /\ Applied = 42)
NoThirdPause    == ~(cfg.b42 = 2 /\ p.mail = "queued" /\ p.stage = "waiting")
NoThirdProgress == ~(cfg.b42 = 2 /\ p.first.value = "X" /\ Decision = "Y" /\ Applied = 44)
NoHeldMajority  == ~(Power(43).A = 1 /\ f.precommits[43] = {"B"} /\ Decided >= 43)
NoThreeAhead    == ~(p.stage = "waiting" /\ Applied = 41 /\ Decided = 44)
NoBothNeeded    == ~(cfg.b42 = 2 /\ f.votes[43] = {"B"} /\ f.precommits[43] = {})
NoJointResume   == ~(cfg.b42 = 2 /\ Applied = 44 /\ f.precommits[43] = {"A","B"})
NoLateCatchUp   == ~(p.late /\ Applied = 44 /\ f.precommits[43] = {"B"})
NoBlockAfterPeer == ~(Applied = 44 /\ f.afterDecision[43] = "block"
                       /\ f.afterDecision[44] = "block")
NoNilAfterPeer == ~(Applied = 44 /\ f.afterDecision[43] = "nil"
                     /\ f.afterDecision[44] = "nil" /\ Saved = 2)
NoMixedDelivery == ~(Applied = 44 /\ f.afterDecision[43] = "block"
                      /\ f.afterDecision[44] = "nil")
NoResumeVoting == ~(Applied = 44 /\ f.afterDecision[43] = "nil"
                     /\ f.afterDecision[44] = "block")
AtRosterLimit == Applied = 44 /\ c.cuts[3] = ParentCut /\ ~Within(45,c.cuts[3])
NoRosterIncluded == ~(AtRosterLimit /\ c.included.height = 41 /\ ~Within(45,c.final))
NoRosterFinal == ~(AtRosterLimit /\ Within(45,c.final) /\ ~Within(45,c.matched))
NoRosterMatched == ~(AtRosterLimit /\ Within(45,c.matched) /\ ~Within(46,c.final))
NoSignedBeforePoll == ~(AtRosterLimit /\ "A" \in f.precommits[45] /\ c.matched = ParentCut)
NoSecondLimit == ~(Applied = 45 /\ c.included.height = 42 /\ ~Within(46,c.final))
NoSecondPollCommit == ~(Applied = 46 /\ c.matched.height = 42 /\ f.precommits[46] = {"A","B"})
NoUnpolledPair == ~(Applied = 46 /\ c.matched = ParentCut /\
                    f.precommits[45] = {"A","B"} /\ f.precommits[46] = {"A","B"})
NoIndependentDecision == ~(Applied = 46 /\ f.precommits[45] = {"B"} /\ f.precommits[46] = {"B"})
NoInvalidReject == ~(cfg.outcome = "invalid" /\ p.first.value = "nil")
NoAnchorRetry   == ~(cfg.b42 = 2 /\ cfg.l1 = "lag" /\ Decision = "Y" /\ Learned)
NoSoloRecovery  == ~(cfg.b42 = 0 /\ cfg.outcome = "syncing" /\ Decision = "X" /\ Learned)

NoDelayedCommit      == ~(f.received = "X" /\ f.gate = "confirmed" /\ ~f.ready /\ Decided = 43)
NoDoubleWaitRecovery == ~(cfg.outcome = "syncing" /\ cfg.l1 = "confirmed" /\ f.late
                          /\ Applied = 44 /\ f.received = "X")

RejectedX == p.first.value = "nil" /\ Decision = "X"
NoLagWait      == ~(RejectedX /\ cfg.l1 = "lag" /\ view.finalized = 100
                    /\ f.gate = "waiting" /\ Decided = 43)
NoOfflineWait  == ~(RejectedX /\ cfg.l1 = "unreachable" /\ f.gate = "waiting")
NoTimeoutWait  == ~(RejectedX /\ cfg.l1 = "timeout" /\ f.gate = "waiting")
NoL1Recovery   == ~(RejectedX /\ f.waited /\ Applied = 44 /\ "A" \in f.votes[44])
NoContradiction == ~(RejectedX /\ f.waited /\ f.gate = "halted" /\ Decided = 43)
NoBothWaits    == ~(RejectedX /\ f.waited /\ f.late /\ Applied = 44)
NoFreshVote    == ~(cfg.sameAnchor /\ p.first.value = "nil" /\ p.retry = "Y")
NoRepeatNil    == ~(cfg.sameAnchor /\ p.retry = "nil" /\ Decision = "Y" /\ Applied = 44)
NoThirdReject  == ~(cfg.b42 = 2 /\ p.peer = "X" /\ p.first.value = "nil"
                    /\ p.retry = "Y" /\ Decision = "Y" /\ Applied = 44)

NoParentMatch == ~(cfg.xHeight = 41 /\ c.matched.height = 41 /\ Decision = "X")
NoAboveParent == ~(p.alert /\ c.final.height = 42 /\ ~Trusted /\ ~c.revoked /\ CanSign(42))
NoAnchorConflict == ~(p.alert /\ c.revoked /\ ~CanSign(42))
NoMatchedLock == ~(CheckpointVote /\ Trusted /\ Polled42 /\ p.locked)
NoAheadNil == ~(CheckpointVote /\ c.final.height = 42 /\ p.precommit = "nil" /\ ~Trusted)
NoAlertBeforePoll == ~(CheckpointVote /\ p.alert /\ Trusted /\ p.first.value = "nil")
NoHaltBeforeProposal == ~(CheckpointVote /\ c.revoked /\ p.stage = "checking")
NoHaltBetweenVotes == ~(CheckpointVote /\ c.revoked /\ p.first.value = "nil" /\ p.precommit = "none")
NoHaltAfterNil == ~(CheckpointVote /\ c.revoked /\ p.precommit = "nil")
NoAhead == ~(Applied = 41 /\ c.final.height = 42 /\ ~Trusted /\ Decided = 43)
NoPending == ~(Applied = 43 /\ c.final.height = 42 /\ ~Trusted /\ ~c.revoked)
NoRejoin == ~(c.lagged /\ c.matched.height = 42 /\ Applied = 44 /\ c.cuts[3].height = 40)
NoPendingReadMiss == ~(c.waitedForRecord /\ Applied = 43 /\ c.final.height = 42 /\ ~Trusted /\ ~c.revoked)
NoELConflict == ~(cfg.fault = "latestEL" /\ c.lagged /\ Applied = 42 /\ c.revoked)
NoLateTarget == ~(cfg.fault = "latestEL" /\ c.final.height = 42 /\ ~c.lagged
                  /\ ~Trusted /\ "A" \in f.votes[44] /\ ENABLED Precommit("A"))
NoLateConflict == ~(cfg.fault = "latestEL" /\ ~c.lagged /\ Applied = 43 /\ c.revoked)
NoRecordRetry == ~(c.waitedForRecord /\ c.matched.height = 42 /\ Trusted)
NoWrongPin == ~(cfg.fault = "recordPin" /\ c.revoked /\ ~c.waitedForRecord /\ ~CanSign(44))
NoWrongPinAfterWait == ~(cfg.fault = "recordPin" /\ c.revoked /\ c.waitedForRecord /\ ~CanSign(44))
NoRecordConflict == ~(cfg.fault = "recordEL" /\ c.revoked)
NoCometConflict == ~(cfg.fault = "comet" /\ c.revoked /\ Applied = 43)
NoLostTrustBeforeSign == ~(c.revoked /\ "A" \in f.votes[44] /\ f.precommits[44] = {})
NoLostTrustAfterSign == ~(c.revoked /\ "A" \in f.precommits[44] /\ Decided = 43)

NoAtLimit == ~(cfg.limit = 2 /\ Decided = 42 /\ c.cuts[1].height = 40)
NoIncluded == ~(c.included.height = 42 /\ c.final.height = 40 /\ Decided = 42)
NoFinalOnly == ~(c.final.height = 42 /\ c.candidate.height = 40 /\ Decided = 42)
NoAdopted == ~(cfg.limit = 2 /\ Applied = 44 /\ c.cuts[1].height = 40
               /\ c.cuts[2].height = 42 /\ c.cuts[3].height = 42)
NoTwoLandings == ~(cfg.limit = 1 /\ Applied = 44 /\ c.cuts[2].height = 42
                   /\ c.cuts[3].height = 43)
NoWhileSyncing == ~(~f.ready /\ Decided = 43 /\ c.cuts[2].height = 42 /\ Applied = 41)
NoStaleReject == ~(cfg.limit = 1 /\ p.first.value = "nil" /\ p.retry = "Y"
                    /\ Decision = "Y" /\ c.cuts[1].height = 41)

\* A pending record affects public trust and a fresh admission differently.
NoLivePending == ~(s.phase = "live" /\ ~Trusted /\ ~c.revoked /\ c.final.height = 42
                   /\ "A" \in f.votes[44] /\ ENABLED Precommit("A"))
NoSyncHandshake == ~(s.phase = "checking" /\ Applied = 41 /\ c.final.height = 42)
NoFreshCheck == ~(s.phase = "checking" /\ Saved = 1 /\ c.matched = Unmatched
                  /\ c.final.height = 40 /\ ~CanSign(44))
NoResumePending == ~(s.phase = "checking" /\ Saved = 1 /\ s.stores = "same"
                     /\ c.final.height = 42 /\ ~Matched /\ ~CanSign(44))
NoReplayCommit == ~(s.restartStep = 2 /\ s.reply = "saved" /\ Applied = 44
                    /\ cfg.b44 = 0 /\ f.precommits[44] = {"A"})
NoRetryConflict == ~(s.request = "nil" /\ s.reply = "refused" /\ Saved = 1)
NoEarlierStep == ~(s.request = "prevote" /\ s.reply = "refused" /\ Saved = 2)
NoUnsentRestart == ~(s.phase = "checking" /\ Saved = 2 /\ f.precommits[44] = {})
NoUnsentWait == ~(s.restartStep = 2 /\ s.phase = "live" /\ s.reply = "none" /\ Trusted
                  /\ cfg.b44 = 0 /\ f.precommits[44] = {} /\ ~ENABLED <<Internal>>_vars)
NoUnsentReplay == ~(s.restartStep = 2 /\ Saved = 2 /\ s.reply = "saved" /\ f.precommits[44] = {})
NoRebuiltWait == ~(s.stores = "rebuilt" /\ Trusted /\ Saved = 1 /\ Applied = 43
                    /\ Decided = 44 /\ ~CanSign(44))
NoRebuiltStall == ~(cfg.exercise = "restart" /\ cfg.b44 = 0 /\ s.stores = "rebuilt"
                     /\ Applied = 43 /\ Saved = 1 /\ Trusted /\ ~ENABLED <<Internal>>_vars)
NoRebuiltResume == ~(s.stores = "rebuilt" /\ Saved = 1 /\ Applied = 44 /\ s.phase = "live")
NoUncertainHistory == ~(s.stores = "uncertain" /\ Trusted /\ Applied = 44 /\ ~CanSign(45))
NoRestartMissing == ~(c.waitedForRecord /\ s.phase = "checking" /\ c.matched = Unmatched /\ ~Trusted)
NoRestartMismatch == ~(cfg.fault = "restartComet" /\ c.revoked /\ s.phase = "checking")

NoFirstCut == ~(jobs.result = "ok" /\ Frontier = 44 /\ jobs.saved[1].tip.height = 44
                /\ inbox.records[44].parent = 42 /\ c.final.height = 41)
NoSecondCut == ~(jobs.result = "ok" /\ Frontier = 44 /\ jobs.saved[1].tip.height = 44
                 /\ inbox.records[44].parent = 43 /\ inbox.records[43].parent = 42)
NoSkippedCut == ~(jobs.result = "ok" /\ Frontier = 44 /\ jobs.saved[1].tip.height = 44
                  /\ inbox.records[44].parent = 43 /\ 42 \notin DOMAIN inbox.records
                  /\ c.matched.height = 44)
NoEqualTip == ~(jobs.result = "settled" /\ Frontier = 44 /\ jobs.saved[1].tip.height = 44)
NoOvertaken == ~(jobs.result = "settled" /\ Frontier = 44 /\ jobs.saved[1].tip.height = 43)
NoMissingParent == ~(jobs.result = "missing")
NoShortCuts == ~(jobs.result = "count")
NoBadCutEL == ~(jobs.test = "wrongEL" /\ jobs.result = "frontier")
NoBadCutComet == ~(jobs.test = "wrongComet" /\ jobs.result = "frontier")
NoSecondCutConflict == ~(Frontier = 43 /\ jobs.test = "wrongComet" /\ jobs.result = "frontier")
NoForeignParent == ~(jobs.test = "parentComet" /\ jobs.result = "proof")
NoInteriorProof == ~(jobs.test = "interior" /\ jobs.result = "proof")
NoSuffixBlobs == ~(jobs.test = "suffix" /\ jobs.result = "proof")
NoSignalRevert == ~(jobs.result = "signal" /\ Frontier = 42 /\ inbox.signal.height = 42)

NoLandFirst == ~(jobs.auth = "moved" /\ jobs.result = "ok" /\ inbox.nonce = 0 /\ ~jobs.expired)
NoRecoverFirst == ~(jobs.auth = "recovered" /\ ~Recovered
                    /\ jobs.test = "original" /\ jobs.result = "proof")
NoBeforeStart == ~(jobs.auth = "recovered" /\ jobs.test = "original" /\ jobs.result = "range")
NoNonceCancel == ~(jobs.auth = "cancelled" /\ jobs.result = "ok")
NoExpiredAuth == ~(jobs.auth = "expired" /\ jobs.result = "ok")
NoLateSubmission == ~(s.phase = "invalid" /\ jobs.saved # <<>> /\ jobs.result = "pending"
                      /\ ENABLED <<External /\ jobs'.result = "proof">>_vars)
NoOldCutAfterRecovery == ~(Recovered /\ Frontier = 42 /\ jobs.test = "original"
                           /\ jobs.result = "frontier" /\ jobs.saved[1].parent.height = 41)
NoNewLanding == ~(Recovered /\ c.matched.height = 42
                  /\ jobs.test = "original" /\ jobs.result = "proof"
                  /\ inbox.records[41].generation = 0 /\ inbox.records[42].generation = 1)

NoQuietRecovery == ~(s.source = "poll" /\ s.phase = "halted" /\ Saved = 1)
NoSupersededRestart == ~(s.source = "session" /\ s.phase = "halted" /\ Saved = 1)
NoSupersededObserver == ~(s.source = "session" /\ s.stores = "rebuilt" /\ Saved = 1)
NoNewerProposal == ~(s.source = "proposal" /\ s.phase = "retired")
NoNewerDecision == ~(s.source = "decided" /\ s.phase = "halted")
NoWrongFallback == ~(s.phase = "invalid" /\ s.offer[1].keys = "B")
NoStartMismatch == ~(AtStart /\ cfg.fault = "startEL" /\ c.revoked /\ ~CanSign(42))
NoStartCometMismatch == ~(AtStart /\ cfg.fault = "startComet" /\ c.revoked /\ ~CanSign(42))
NoStartMatch == ~(Recovered /\ Applied = 41 /\ c.matched = Origin /\ s.phase = "live"
                  /\ inbox.records[41].generation = 0 /\ CanSign(42))
NoDiscard == ~(Recovered /\ Applied = 41 /\ s.step[0] = 2 /\ Saved = 0 /\ ~Trusted)
NoDomainRetry == ~(Recovered /\ Applied = 43 /\ CanSign(44) /\ ~Admit(0,44) /\ Saved = 0)
NoBothDomains == ~(Recovered /\ Applied = 44 /\ s.step[0] = 2 /\ s.step[1] = 2)

============================================================================
