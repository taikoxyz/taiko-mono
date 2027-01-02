------------------------ MODULE RecoveryVoteTrace ------------------------
EXTENDS AdmissionTrace

\* Use the original three input sets and their common admission actions.
\* The timed history is filtered only after adding worker observations.
Early == INSTANCE AdmissionTrace WITH Scenario <- "GenerationExit"
ProposalCase == INSTANCE AdmissionTrace WITH Scenario <- "ProposalRefresh"
CommitCase == INSTANCE AdmissionTrace WITH Scenario <- "CommitRefresh"
VARIABLES miss, elapsed, due, reads, haltEvidence, samples
voteVars == <<vars,history,mode,miss,elapsed,due,reads,haltEvidence,samples>>
VoteInit ==
    /\ Early!AdmissionInit \/ ProposalCase!AdmissionInit \/ CommitCase!AdmissionInit
    /\ miss \in {"finalized"} \cup (IF mode \in {352,412} THEN {"none"} ELSE {})
                              \cup (IF mode >= 412 /\ mode # 462 THEN {"record"} ELSE {})
    /\ elapsed = 0 /\ due = 0 /\ reads = 0 /\ haltEvidence = 0 /\ samples = <<>>
    /\ Exporting \/ mode \in {log[1][1] : log \in Logs}

Timed(row) == samples' = Append(samples,row \o <<elapsed',reads',haltEvidence'>>)
\* A temporary miss on the first released worker tick keeps the matched
\* target. Each intervening callback runs but performs no L1 read.
Missed ==
    /\ Trusted /\ elapsed' = 1 /\ due' = elapsed' + 30 /\ reads' = reads + 1
    /\ UNCHANGED <<vars,history,mode,haltEvidence>>
    /\ Timed(Row(46,32))

\* The higher target has already been adopted when its full record is
\* unavailable. Both state transitions occur in one callback. No backoff
\* applies while the new target is unmatched.
MissRecord ==
    /\ UNCHANGED <<mode,history,haltEvidence>> /\ Next
    /\ IF c.final.height < c.included.height
       THEN FinalizeLanding /\ UNCHANGED <<elapsed,due,reads,samples>>
       ELSE /\ ReadRecord /\ c'.waitedForRecord /\ ~Trusted'
            /\ elapsed' = 1 /\ due' = elapsed' + 1 /\ reads' = reads + 1
            /\ Timed(Row(50,41)')
HoldTicks ==
    /\ elapsed' = elapsed + 1 /\ elapsed' < due
    /\ UNCHANGED <<vars,history,mode,due,reads,haltEvidence>>
    /\ IF elapsed' + 1 = due THEN Timed(Row(47,33)) ELSE UNCHANGED samples
ReadNow ==
    /\ elapsed' = elapsed + 1 /\ elapsed' >= due /\ reads' = reads + 1
    /\ UNCHANGED due

\* A changed generation is observed by Discover, after which the
\* launcher exits separately. Carry the previous poll at every other step.
RunAdmission ==
    /\ AdmissionNext
    /\ IF history' = history
       THEN UNCHANGED <<elapsed,due,reads,haltEvidence,samples>>
       ELSE /\ IF LastStep' = 29
               THEN ReadNow /\ haltEvidence' = 1
               ELSE UNCHANGED <<elapsed,due,reads,haltEvidence>>
            /\ Timed(history'[Len(history')])

\* With no recovery the due tick either finds the previous target or
\* authenticates a higher one and immediately reads its full record.
MatchAgain ==
    /\ UNCHANGED <<mode,history,haltEvidence>>
    /\ IF c.final.height < c.included.height
       THEN Next /\ FinalizeLanding /\ ReadNow /\ UNCHANGED samples
       ELSE /\ IF Matched THEN UNCHANGED vars /\ ReadNow
               ELSE /\ Next /\ ReadRecord /\ Trusted'
                    /\ IF miss = "record" THEN ReadNow ELSE UNCHANGED <<elapsed,due,reads>>
            /\ Timed(Row(48,34)')

\* Reload FilePV after the launcher has stopped. An app that wrote
\* evidence must refuse to open. The unchanged cases only reopen stores.
SavedKind ==
    CASE s.precommit45 = "block" -> 40 [] s.precommit45 = "nil" -> 39
      [] s.vote45 = "block" -> 38 [] s.vote45 = "nil" -> 37
      [] s.prepare45 # "none" -> 36 [] OTHER -> 35
ReloadSigner ==
    /\ UNCHANGED <<vars,history,mode,elapsed,due,reads>>
    /\ haltEvidence' = IF haltEvidence = 1 THEN 2 ELSE 0
    /\ Timed(Row(49,SavedKind))

FinishedVote == samples # <<>> /\ samples[Len(samples)][2] = 49
\* Pause after R if recovery follows the proposal. Otherwise pause
\* before the next consensus action, including on the stable controls.
WaitHere == LastStep = 33 \/ (LastStep = 14 /\ (GenerationChange \/ mode \in {382,452,532}))
VoteNext ==
    /\ ~FinishedVote /\ UNCHANGED miss
    /\ IF history = <<>> THEN RunAdmission
       ELSE IF LastStep = 14 /\ elapsed = 0 /\ miss # "none"
            THEN IF miss = "finalized" THEN Missed ELSE MissRecord
       ELSE IF WaitHere /\ elapsed + 1 < due THEN HoldTicks
       ELSE IF ~Complete THEN RunAdmission
       ELSE IF s.phase = "live" /\ samples[Len(samples)][2] # 48 THEN MatchAgain
       ELSE ReloadSigner
    /\ Exporting \/ samples' = samples \/ \E log \in Logs :
          Len(samples') <= Len(log) /\ samples' = SubSeq(log,1,Len(samples'))

\* Use the earlier signing events to check the recorded classification.
\* Block prevotes and nil prevotes share disk code 3.
ExpectedKind ==
    LET events == {history[i][8] : i \in DOMAIN history}
    IN CASE 17 \in events -> 40 [] 11 \in events -> 39 [] 8 \in events -> 38
         [] 9 \in events \/ 10 \in events -> 37
         [] 13 \in events \/ 14 \in events -> 36 [] OTHER -> 35
Deadline == CASE miss = "none" -> 1 [] miss = "record" -> 2 [] OTHER -> 31
ReadCount == IF miss = "none" THEN 1 ELSE 2
VoteOrder ==
    /\ elapsed > 0 => due = (IF miss = "none" THEN 0 ELSE Deadline)
    /\ \A i \in DOMAIN samples :
          LET row == samples[i]
              step == row[2]
              receipt == SubSeq(row,11,13)
          IN CASE step = 46 -> receipt = <<1,1,0>> /\ row[4] = 2
               [] step = 47 -> receipt = <<30,1,0>> /\ row[4] = 2
               [] step = 50 -> receipt = <<1,1,0>> /\ row[4] = 1 /\ row[5] = 42
               [] step = 48 -> receipt = <<Deadline,2,0>> /\ row[4] = 2
               [] step \in {29,30} -> receipt = <<Deadline,ReadCount,1>> /\ row[4] = 3
               [] step = 49 -> receipt = <<elapsed,reads,haltEvidence>>
               [] OTHER -> receipt = (IF i = 1 THEN <<0,0,0>> ELSE SubSeq(samples[i-1],11,13))
    /\ elapsed \in 0..Deadline
    /\ reads = IF elapsed = 0 THEN 0 ELSE IF elapsed = Deadline THEN ReadCount ELSE 1
    /\ elapsed > 0 /\ elapsed < Deadline =>
          /\ c.matched.height = 40
          /\ IF miss = "record" THEN ~Trusted /\ c.final.height = 42 /\ c.waitedForRecord
             ELSE Trusted /\ c.final.height = 40
    /\ haltEvidence = IF s.phase # "halted" THEN 0 ELSE IF FinishedVote THEN 2 ELSE 1
    /\ s.phase = "halted" => elapsed = Deadline /\ s.source = "poll"
    /\ FinishedVote =>
          /\ LET last == samples[Len(samples)]
             IN /\ last[8] = ExpectedKind /\ last[6] = history[Len(history)][6]
                /\ last[3] = Applied /\ last[7] = 1
          /\ elapsed = Deadline
          /\ IF inbox.generation = 0 THEN Trusted /\ c.matched = c.included
             ELSE s.launch = "exited"

VoteSpec == VoteInit /\ [][VoteNext]_voteVars /\ WF_voteVars(VoteNext)
VoteProgress ==
    /\ [][elapsed' \in elapsed..(elapsed+1) /\ haltEvidence' >= haltEvidence]_voteVars
    /\ ((Exporting /\ samples = <<>>) ~> FinishedVote)
VoteReport ==
    IF FinishedVote /\ (Exporting \/ samples \in Logs)
    THEN PrintT("ETNA " \o ToString(samples)) ELSE TRUE
============================================================================
