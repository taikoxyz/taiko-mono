------------------------------- MODULE Signer -------------------------------
EXTENDS Checkpoint, SignHistory

\* One file per full chain ID. Keep the history at 44/0 even if w.vote
\* or w.precommit later advances the file to round 1. The network can
\* lag the file. At 44/0, 0 is unsigned, 1 a prevote, 2 the precommit.
NewSigner ==
    [domain |-> 0, phase |-> "live", source |-> "none", offer |-> <<>>,
     step |-> [d \in 0..1 |-> 0], stores |-> "running", cleanup |-> "none",
     restartStep |-> 0, request |-> "none", reply |-> "none", launch |-> "off",
     evidence |-> "none", atHalt |-> "none",
     prepare45 |-> "none", verdict45 |-> "none", vote45 |-> "none", precommit45 |-> "none",
     replay |-> [stage |-> "idle", path |-> "none", key |-> FALSE]]
Saved == s.step[s.domain]

\* RECOV-8.2-2. An owner match at H-1 permits resuming with these stores.
\* A rebuilt home must catch up through H, even if peers have decided H.
OwnerMatches == s.stores = "same" \/ s.cleanup = "pending"
HoldsHistory(h) == CanResumeAt(Applied, h, OwnerMatches)
MayResume ==
    /\ s.stores # "uncertain"
    /\ Saved = 0 \/ HoldsHistory(IF Reopened THEN 45 ELSE 44)
Eligible == s.phase = "checking" /\ Trusted /\ MayResume
Activate ==
    /\ ~Admission /\ Eligible
    /\ s' = [s EXCEPT !.phase = "live"]

\* SYNC-9-10. The observer's successful poll only requests an exec.
\* The replacement process queries the app again. A successful check
\* and owner write precede construction of the node with FilePV.
RequestExec ==
    /\ Admission /\ s.launch = "observer" /\ Eligible
    /\ s' = [s EXCEPT !.launch = "requested"]
CheckOnExec ==
    /\ Admission /\ s.launch = "requested" /\ s.phase = "checking"
    /\ ScheduledLanding => c.included.height = 42
    /\ s' = [s EXCEPT !.launch = IF Eligible THEN "written" ELSE "observer"]
StartWithKey ==
    /\ Admission /\ s.launch = "written" /\ s.phase = "checking"
    /\ s' = [s EXCEPT !.launch = "installed", !.phase = "live"]
\* A fatal worker poll closes ABCI. The launcher observes the disconnect
\* and exits separately, leaving both the owner marker and FilePV intact.
ExitLauncher ==
    /\ ExitRun /\ s.phase = "halted" /\ s.launch \in {"installed","replaying"}
    /\ s' = [s EXCEPT !.launch = "exited"]
LastBallot ==
    CASE s.precommit45 # "none" -> "precommit"
      [] s.vote45 # "none" -> "prevote"
      [] s.verdict45 = "accept" -> "accepted"
      [] OTHER -> "earlier"
\* The worker takes a scheduled turn after the launcher installs FilePV.
\* With a readable record and writable evidence file the comparison,
\* evidence write and app exit are one step relative to held consensus.
CheckpointWorker ==
    /\ CheckpointExit /\ s.phase = "live" /\ c.included.height = 42
    /\ \/ FinalizeLanding /\ UNCHANGED s
       \/ /\ ReadRecord /\ UNCHANGED c.waitedForRecord
          /\ IF c'.revoked
             THEN s' = [s EXCEPT !.phase = "halted", !.evidence = "saved", !.atHalt = LastBallot]
             ELSE UNCHANGED s
ReopenWithEvidence ==
    /\ CheckpointExit /\ s.launch = "exited" /\ s.evidence = "saved"
    /\ s' = [s EXCEPT !.evidence = "blocked"]
\* The older copy has a matching marker but no local block to replay.
\* After the handshake the launcher checks the durable head before block
\* sync, independently of the trust worker. The saved vote stays intact.
ForgetOlderStores ==
    /\ s.cleanup = "pending" /\ Applied < 43
    /\ s' = [s EXCEPT !.cleanup = "cleared"]
LauncherWork == RequestExec \/ CheckOnExec \/ StartWithKey \/ ExitLauncher
                \/ ReopenWithEvidence \/ ForgetOlderStores

\* Once installed, the key stays with CometBFT while a newer target is
\* pending, even after rejecting a checkpoint above the parent (CONS-3.4-16).
\* This is app-side eligibility. ShutdownRace separately checks an
\* installed FilePV between ABCI disconnect and launcher termination.
Admit(domain, h) ==
    /\ s.phase = "live" /\ ~c.revoked
    /\ domain = s.domain /\ h = Applied + 1
CanSign(h) == Admit(s.domain, h)

\* One process restart. The new app has to check the latest target even
\* if it is identical to the one matched by the previous process.
Restart ==
    /\ cfg.exercise \notin {"none","roster"} /\ ~Recovered /\ s.stores = "running"
    /\ s.phase = "live" /\ ~c.revoked
    /\ CASE cfg.keyRestart = "cache" -> f.build44 = "ready" /\ Saved = 0
          [] cfg.keyRestart = "pending" -> f.write44 = "pending"
          [] cfg.keyRestart = "disk" -> Applied = 44
          [] OTHER -> Decided = 43 /\ (Saved > 0 \/ (cfg.exercise = "restart" /\ Applied = 41))
    /\ WalMode => Saved = 2 /\ w.proposal = "none"
    /\ \E stores \in IF Saved = 0 \/ WalMode \/ KeyRestart THEN {"same"}
                     ELSE IF cfg.exercise = "restart" THEN {"same","rebuilt","uncertain"}
                     ELSE {"same","rebuilt"} :
         /\ s' = [s EXCEPT !.phase = "checking", !.stores = stores, !.restartStep = Saved]
         /\ c' = [c EXCEPT !.matched = Unmatched, !.waitedForRecord = FALSE,
                           !.final = IF KeyRestart THEN c.included ELSE @]

\* In SignerRestart the precommit is written in a separate step before
\* broadcast. Other fixtures combine persistence and delivery.
RecordVote ==
    IF "A" \in (f'.votes[44] \ f.votes[44]) \/ (~Nil44 /\ Nil44')
    THEN s' = [s EXCEPT !.step[s.domain] = 1]
    ELSE IF "A" \in (f'.precommits[44] \ f.precommits[44])
            \/ (f'.afterDecision[44] = "nil" /\ f.afterDecision[44] = "none")
    THEN s' = [s EXCEPT !.step[s.domain] = 2]
    ELSE UNCHANGED s

\* For 44/0 the saved value in this fixture is the block. A matching
\* retry may differ in timestamp. A refusal does not consume that option.
RetryVote ==
    /\ cfg.exercise = "restart" /\ s.stores = "same" /\ s.reply # "saved"
    /\ s.restartStep > 0 /\ Saved = s.restartStep /\ CanSign(44) /\ Decided = 43
    /\ "A" \notin f.precommits[44]
    /\ \E request \in IF s.reply = "refused" THEN {"same"}
                      ELSE {"same","nil"} \cup (IF Saved = 2 THEN {"prevote"} ELSE {}) :
         LET step == IF request = "prevote" THEN 1 ELSE Saved
             block == request # "nil"
         IN s' = [s EXCEPT !.request = request,
                  !.reply = IF step = Saved /\ block THEN "saved" ELSE "refused"]

SignerSafety ==
    \* Rejection can precede the worker's independent comparison.
    /\ p.alert => (CanSign(42) <=> ~c.revoked)
    /\ s.cleanup # "none" =>
         /\ cfg.exercise = "restore" /\ s.stores = "rebuilt"
         /\ s.cleanup \in {"pending","cleared"}
         /\ s.cleanup = "pending" => Applied = 42 /\ s.phase = "checking"
         /\ Applied = 43 => ~OwnerMatches /\ ~CanSign(44)
    /\ (Saved >= 1) <=> ("A" \in f.votes[44] \/ Nil44 \/ f.afterDecision[44] = "nil"
                         \/ cfg.join = "fenced"
                         \/ cfg.exercise = "restore" \/ Admission)
    /\ cfg.exercise \in {"restore","admission"} =>
         /\ s.restartStep = 1 /\ (Applied < 44 /\ s.stores = "rebuilt" => s.phase = "checking")
         /\ Applied = 42 => s.phase = "checking" /\ Saved = 1
    /\ IF Admission THEN
          /\ s.launch \in {"observer","requested","written","installed","exited","reopening","replaying"}
          /\ s.launch \in {"reopening","replaying"} => Reopened
          /\ s.launch = "exited" =>
               s.phase = "halted" /\ ((GenerationExit /\ s.source = "poll") \/ (CheckpointExit /\ c.revoked))
          /\ Saved = (IF FirstVote THEN 2 ELSE 1) /\ s.stores = IF Reopened THEN "same" ELSE "rebuilt"
          /\ s.launch # "observer" => Applied >= 44
          /\ s.phase = "live" => s.launch = "installed"
          /\ s.launch = "installed" => s.phase \in {"live","halted"} \/ ParentOffline
          /\ s.launch # "installed" \/ s.phase = "halted" => ~CanSign(Applied+1)
       ELSE s.launch = "off"
    /\ s.evidence # "none" => CheckpointExit /\ s.phase = "halted" /\ c.revoked
    /\ s.evidence = "blocked" => s.launch = "exited"
    /\ (s.atHalt # "none") <=> (s.evidence # "none")
    /\ s.evidence # "none" /\ ~ShutdownRace => s.atHalt = LastBallot
    /\ CheckpointExit =>
         /\ inbox.generation = 0 /\ Applied = 44 /\ Decided = 44
         /\ c.revoked <=> s.phase = "halted"
         /\ c.revoked => c.final.height = 42 /\ c.matched.height = 40 /\ s.evidence # "none"
    /\ s.prepare45 # "none" =>
         /\ FirstVote /\ (s.launch \in {"installed","exited"} \/ Reopened) /\ Saved = 2 /\ Applied >= 44
         /\ s.prepare45 = CASE c.included.height >= 42 -> "envelope"
                            [] inbox.generation = 1 -> "superseded"
                            [] OTHER -> "back_pressure"
    /\ s.verdict45 # "none" =>
         /\ s.prepare45 # "none"
         /\ s.verdict45 = IF c.included.height >= 42 THEN "accept" ELSE "reject"
    /\ s.vote45 # "none" =>
         /\ s.verdict45 # "none"
         /\ s.vote45 = IF s.verdict45 = "accept" THEN "block" ELSE "nil"
    /\ s.precommit45 # "none" =>
         /\ ExitRun /\ s.precommit45 = s.vote45
         /\ IF s.precommit45 = "nil" THEN Decided = 44 ELSE CommitRefresh \/ CheckpointExit
    /\ "A" \in f.precommits[44] \/ f.afterDecision[44] = "nil" => Saved = 2
    /\ Saved = 2 /\ "A" \notin f.precommits[44] /\ f.afterDecision[44] # "nil" =>
         cfg.exercise = "restart" /\ "A" \in f.votes[44] /\ Applied >= 43
    /\ s.stores = "uncertain" => s.phase = "checking" /\ ~CanSign(Applied + 1)
    /\ s.request = "none" <=> s.reply = "none"
    /\ s.request = "same" => s.reply = "saved"
    /\ s.request \in {"nil","prevote"} => s.reply = "refused"
    /\ s.request = "prevote" => Saved = 2
    /\ ~Admit(s.domain, Applied) /\ ~Admit(1 - s.domain, Applied + 1)
    /\ s.phase = "checking" => ~CanSign(Applied + 1)
    /\ c.revoked => ~CanSign(Applied + 1)

SignerOrder ==
    /\ s'.atHalt # s.atHalt => ~c.revoked /\ c'.revoked /\ s'.atHalt = LastBallot
    /\ s'.evidence # s.evidence =>
         /\ CheckpointExit /\ UNCHANGED <<s.launch, s.step, s.prepare45, s.verdict45,
                                         s.vote45, s.precommit45, chain, f>>
         /\ CASE s.evidence = "none" -> s'.evidence = "saved" /\ ~c.revoked /\ c'.revoked
              [] s.evidence = "saved" -> s.launch = "exited" /\ s'.evidence = "blocked"
              [] OTHER -> FALSE
    /\ s'.cleanup # s.cleanup =>
         /\ s.cleanup = "pending" /\ Applied = 42
         /\ s' = [s EXCEPT !.cleanup = "cleared"] /\ UNCHANGED <<f,chain,c>>
    /\ s'.prepare45 # s.prepare45 =>
         /\ s.prepare45 = "none" /\ s.launch = "installed" /\ s.phase = "live"
         /\ s' = [s EXCEPT !.prepare45 = s'.prepare45]
         /\ (s'.prepare45 = "superseded") <=> (inbox.generation # s.domain)
         /\ UNCHANGED <<c, inbox, f, chain>>
    /\ s'.verdict45 # s.verdict45 =>
         /\ s.verdict45 = "none" /\ s.prepare45 # "none" /\ s.phase = "live"
         /\ s' = [s EXCEPT !.verdict45 = s'.verdict45]
         /\ UNCHANGED <<c, inbox, f, chain>>
    /\ s'.vote45 # s.vote45 =>
         /\ s.vote45 = "none" /\ s.verdict45 # "none" /\ (s.phase = "live" \/ LocalVoteWindow)
         /\ s' = [s EXCEPT !.vote45 = s'.vote45]
         /\ UNCHANGED <<c, inbox, f, chain>>
    /\ s'.precommit45 # s.precommit45 =>
         /\ s.precommit45 = "none" /\ (s.phase = "live" \/ LocalVoteWindow) /\ s.vote45 \in {"nil","block"}
         /\ s' = [s EXCEPT !.precommit45 = s.vote45]
         /\ UNCHANGED <<c, inbox, f, chain>>
    /\ s'.launch = "exited" /\ s.launch # "exited" =>
         /\ s.phase = "halted" /\ s.launch \in {"installed","replaying"}
         /\ s' = [s EXCEPT !.launch = "exited"]
         /\ UNCHANGED <<c, inbox, f, chain>>
    /\ Admission /\ s'.launch # s.launch /\ s'.launch # "exited" /\ ~Reopened' =>
         /\ s.phase = "checking" /\ Applied = 44
         /\ UNCHANGED <<c, chain, f, inbox, s.step>>
         /\ CASE s.launch = "observer" ->
                   s'.launch = "requested" /\ c.matched = c.final /\ ~c.revoked
              [] s.launch = "requested" ->
                   s'.launch = IF c.matched = c.final /\ ~c.revoked THEN "written" ELSE "observer"
              [] s.launch = "written" -> s'.launch = "installed" /\ s'.phase = "live"
              [] OTHER -> FALSE
    /\ \A d \in 0..1 :
         /\ s'.step[d] >= s.step[d]
         /\ s'.step[d] # s.step[d] =>
              /\ d = s.domain /\ Applied = 43
              /\ IF f'.afterDecision[44] = "nil" /\ f.afterDecision[44] = "none"
                 THEN s.step[d] = 0 /\ s'.step[d] = 2 /\ Decided = 44
                 ELSE s'.step[d] = s.step[d] + 1
              /\ s.phase = "live" /\ ~c.revoked
              /\ s'.step[d] = 2 /\ cfg.exercise = "restart" =>
                   /\ UNCHANGED f /\ "A" \notin f.precommits[44]
                   /\ "A" \in f.votes[44]
    /\ s'.domain = s.domain =>
         /\ cfg.exercise = "restart" /\ "A" \in (f'.precommits[44] \ f.precommits[44]) =>
              /\ Saved = 2 /\ UNCHANGED s.step
              /\ s.restartStep = 2 => s.reply = "saved"
         /\ s'.stores # s.stores =>
              /\ s.phase = "live" /\ s'.phase = "checking" /\ c'.matched = Unmatched
              /\ s'.restartStep = Saved /\ UNCHANGED <<s.step, chain>>
              /\ IF KeyRestart THEN c'.final = [c.final EXCEPT !.pin = view.finalized]
                 ELSE UNCHANGED c.final
              /\ CASE cfg.keyRestart = "cache" ->
                         Saved = 0 /\ Applied = 43 /\ f.build44 = "ready" /\
                         f' = [f EXCEPT !.build44 = "lost"]
                   [] cfg.keyRestart = "pending" ->
                         f.write44 = "pending" /\ f' = [f EXCEPT !.build44 = "lost", !.write44 = "replay"]
                   [] OTHER -> UNCHANGED f
         /\ s.stores = s'.stores => UNCHANGED s.restartStep
         /\ s'.phase = "live" /\ s.phase # "live" =>
              /\ s.phase = "checking" /\ ~c.revoked /\ s.stores # "uncertain"
              /\ IF Admission THEN s.launch = "written" /\ s'.launch = "installed"
                 ELSE c.matched = c.final /\ inbox.generation = s.domain
              /\ Saved > 0 /\ Applied < 44 => Applied = 43 /\ s.stores = "same"
              /\ UNCHANGED <<s.step, f, chain>>
         /\ s'.request # s.request =>
              /\ s.stores = "same" /\ s.phase = "live" /\ Saved >= 1
              /\ "A" \notin f.precommits[44] /\ Saved = s.restartStep
              /\ UNCHANGED <<s.step, f, chain>>

SignerProgress ==
    /\ (CheckpointExit /\ s.launch = "requested") ~> (s.evidence = "blocked")
    /\ (s.cleanup = "pending") ~> (s.cleanup = "cleared")
    /\ (GenerationExit /\ s.launch \in {"installed","replaying"} /\ inbox.generation = 1)
          ~> (s.launch = "exited" \/ (s.launch = "reopening" /\ s.phase = "halted"))
    /\ (GenerationExit /\ s.vote45 = "nil") ~> (s.precommit45 = "nil" \/ s.phase = "halted")
    /\ (CommitRefresh /\ s.vote45 = "block") ~> (Applied = 45 \/ s.phase = "halted" \/ ParentOffline)
    /\ (FirstVote /\ s.phase = "live") ~> (s.vote45 # "none" \/ s.phase = "halted")
    /\ (s.phase = "checking" /\ s.launch = "requested")
          ~> (s.launch # "requested" \/ s.phase = "halted")
    /\ (s.phase = "checking" /\ s.launch = "written")
          ~> (s.phase \in {"live","halted"})
    /\ (~Reopened /\ s.phase = "checking" /\ Trusted /\ s.stores # "uncertain"
         /\ (Saved = 0 \/ Applied >= 44 \/ (Applied = 43 /\ s.stores = "same")))
          ~> (s.phase = "live" \/ ~Trusted)
    /\ (Applied = 43 /\ s.phase = "live" /\ ~c.revoked /\ CanBuild44 /\ c.final.height + cfg.limit >= 44
         /\ (s.restartStep # 2 \/ s.reply = "saved" \/ "A" \in f.precommits[44]))
          ~> (Decided = 44 \/ RoundShort \/ WalShort \/ s.phase # "live" \/ c.revoked)
=============================================================================
