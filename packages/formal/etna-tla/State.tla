------------------------------- MODULE State -------------------------------
EXTENDS Naturals, Sequences

\* One configuration, network history and local application history.
\* The common prefix through 41 is implicit. A single candidate uses its
\* height as block ID at 43 through 61. The WAL fixture distinguishes X and Y at 44.
VARIABLES cfg, p, chain, f, view, c, s, inbox, jobs, boot, w
vars == <<cfg, p, chain, f, view, c, s, inbox, jobs, boot, w>>
WalMode == cfg.wal # "off"
RosterRun == cfg.exercise = "roster"
\* The delayed voter catches up through 44. Two further decisions
\* use the same explicit vote sets and the retained 1+3 committee.
VoteEnd == IF RosterRun THEN 46 ELSE 44
CheckpointVote == cfg.exercise = "checkpointVote"
KeyScenario == cfg.exercise \in {"fallback", "candidate"}
KeyRestart == cfg.keyRestart # "off"
Handover == cfg.handover # "off"
Rotating == cfg.rotation # 0
StakeSwitch == cfg.rotation \in 27..28
SeatTurnover == cfg.rotation \in 29..31
SeatRefresh == cfg.rotation \in 32..34
SeatWindow == SeatTurnover \/ SeatRefresh
MissRelease == cfg.rotation \in 35..36
MissReturn == cfg.rotation \in 37..38
MissEligibility == cfg.rotation \in 39..40
MissRetry == cfg.rotation \in 41..44
MissWindow == MissRelease \/ MissReturn \/ MissEligibility \/ MissRetry
SixNodes == StakeSwitch \/ SeatWindow \/ MissWindow
Boundary == cfg.rotation \in 7..26 \/ SixNodes
BoundaryTip == cfg.landTo + cfg.limit
SelectionReady == f.selection \in {"candidate", "fallback"}
ColdCandidate == f.selection = "candidate" /\ ~p.prefetched
CanBuild44 == ~ColdCandidate \/ f.build44 = "ready"
WalShort == w.precommit = "nil"
Joining == cfg.join # "off"
FullNodeResume == cfg.exercise = "fullNodeResume"
CommitStorage == cfg.exercise = "storage"
ReplayRestart == cfg.exercise = "replayRestart"
ParentReplay == cfg.exercise = "parentReplay" \/ ReplayRestart
ParentRecovery == cfg.exercise = "parent" \/ ParentReplay
ParentOffline == ParentRecovery /\ s.phase = "offline"
ExecutionRetry == cfg.exercise = "execution" \/ ParentRecovery
Replay45 == cfg.exercise = "replay" \/ CommitStorage
CommitRefresh == cfg.exercise = "commit" \/ Replay45 \/ ExecutionRetry
Reopened == s.replay.stage # "idle"
ProposalRefresh == cfg.exercise = "refresh" \/ CommitRefresh
GenerationExit == cfg.exercise = "exit" \/ ProposalRefresh
ShutdownRace == cfg.exercise = "shutdownRace"
CheckpointExit == cfg.exercise = "checkpointExit" \/ ShutdownRace
ScheduledLanding == CheckpointExit \/ CommitStorage \/ ExecutionRetry
\* An accepted proposal has returned to the local consensus loop. FilePV
\* needs no ABCI round trip for these votes with extensions disabled.
LocalVoteWindow ==
    /\ ShutdownRace /\ s.launch = "installed" /\ s.phase = "halted"
    /\ s.verdict45 = "accept" /\ s.evidence = "saved" /\ c.revoked
ExitRun == GenerationExit \/ CheckpointExit
FirstVote == cfg.exercise = "firstVote" \/ ExitRun
Admission == cfg.exercise = "admission" \/ FirstVote
\* The recovery authorization names one fixed checkpoint before the run.
AdmissionStart == IF ProposalRefresh THEN cfg.landTo ELSE 40
\* AtTip supplies no decisions above 41. Other joiners have two more
\* blocks available from peers and start from an older retained record.
HaltedJoin == cfg.exercise = "haltedJoin"
JoinRefresh == cfg.exercise = "joinRefresh"
FullJoin == HaltedJoin \/ JoinRefresh
AtTip == cfg.exercise = "stalled" \/ FullJoin
\* The local native proof network starts at its first checkpoint.
\* Other applications can have earlier history below the same anchor.
FromSwitch == cfg.exercise = "fromSwitch"
InitialStart ==
    CASE FromSwitch -> cfg.base
      [] ~Joining -> IF SixNodes THEN 0 ELSE IF Boundary THEN 40 ELSE 39
      [] Joining /\ ~AtTip -> 29
      [] cfg.join = "origin" -> 41
      [] cfg.join = "one" -> 40
      [] cfg.join = "two" -> 39
      [] cfg.join = "three" -> 38
      [] OTHER -> 31
JoinEnd == IF AtTip THEN 41 ELSE 43
ImportHeight == CASE ~AtTip \/ cfg.join \in {"between","linked"} -> 39
                  [] cfg.join = "shallow" -> 33
                  [] cfg.join = "empty" -> InitialStart
                  [] OTHER -> 41
JoinEL(h) == CASE h = 37 -> "e37" [] h = 38 -> "e38" [] h = 39 -> "e39"
               [] h = 40 -> "e40" [] h = 41 -> "e41"
\* The Go control supplies the later round-zero proposer comparison.
WrongAuthor == Joining /\ boot.author = "other"
Nil44 == f.author = "nil"
RoundShort == Nil44 /\ cfg.b44 = 2 /\ f.votes[44] = {"B"}
Recovered == s.domain = 1
RecoveryBlock == 102
Decided == 41 + Len(chain)
Applied == boot.prefix + Len(f.blocks)
\* Normally wait for durable app and Comet state. StakeSwitch also lets
\* checkpoint 126 land after decision 137 but before its FinalizeBlock.
AtSnapshotLimit ==
    Boundary /\ Applied \in 53..(BoundaryTip-1) /\ Decided = Applied /\ f.seats.cut # "open"
PendingStakeSwitch == StakeSwitch /\ Applied = 53 /\ Decided = 54
Decision == IF chain = <<>> THEN "none" ELSE chain[1]
\* Proposal labels can repeat after recovery. EL extraData and the Comet
\* chain ID distinguish blocks above the unchanged generation start.
EL(h, id) == IF h <= 41 THEN id ELSE <<s.domain,id>>
BlockAt(blocks, h) ==
    IF h \in 39..41 THEN JoinEL(h) ELSE EL(h,blocks[h - 41])
============================================================================
