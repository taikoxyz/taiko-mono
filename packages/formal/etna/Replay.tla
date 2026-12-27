------------------------------ MODULE Replay ------------------------------
EXTENDS Recovery

\* Comet has block 45 but its state store ends at 44. f.finalized45
\* remembers the first response. Only f.blocks determines the Info height.
Reopen45 ==
    /\ Replay45 /\ ~Reopened /\ s.phase = "live" /\ f.finalized45
    /\ s' = [s EXCEPT !.phase = "checking", !.launch = "reopening",
                      !.stores = "same", !.replay.stage = "open"]
    /\ c' = [c EXCEPT !.matched = Unmatched, !.foreign = FALSE]
    /\ UNCHANGED f

\* newNode checks the key before the handshake. Stop before starting
\* consensus on this boot. The owner and signing file survive the crash.
BeginReplay ==
    /\ s.replay.stage = "open"
    /\ s' = [s EXCEPT !.launch = "replaying", !.replay.stage = "started",
                     !.replay.path = IF Applied < Decided THEN "live" ELSE "saved",
                     !.replay.key = Eligible]
ReplayResponse ==
    /\ s.replay.stage = "started"
    /\ IF s.replay.path = "live"
       THEN Ancestor(c.cuts[4], f.blocks) /\ Within(45, c.cuts[4]) /\ f.ready
       ELSE Applied = 45
    /\ s' = [s EXCEPT !.replay.stage = "response"]
ReplayCommit ==
    /\ s.replay.stage = "response" /\ s.replay.path = "live"
    /\ Persist45 /\ UNCHANGED <<s,c>>
SaveCometState ==
    /\ s.replay.stage = "response" /\ Applied = 45
    /\ s' = [s EXCEPT !.replay.stage = "done"]
ReplayWork ==
    /\ Reopened /\ s.phase = "checking"
    /\ \/ (BeginReplay \/ ReplayResponse \/ SaveCometState) /\ UNCHANGED <<c,f>>
       \/ ReplayCommit
       \* ReadRecord may discard one response from a different pin. Its
       \* history flag survives the retry with the correct L1 block.
       \/ inbox.generation = s.domain /\ (FinalizeLanding \/ ReadRecord)
          /\ UNCHANGED <<s,f>>

\* CommitStorage uses the existing decision, Commit and replay actions.
\* The EL keeps the executed block. Pending state lives in one app process.
\* A cold fallback decision can block after forkchoice and before a response.
ExecutionHead == IF Applied < 45 /\ (f.finalized45 \/ f.keys45 \in {"waiting","available"})
                 THEN 45 ELSE Applied
Pending45 ==
    /\ f.finalized45 /\ Applied = 44
    /\ ~Reopened \/ (s.replay.path = "live" /\ s.replay.stage = "response")

\* Each failed create precedes the rename. The next attempt can use a
\* writable path. No assumption is made about a write after the rename.
FailWrite ==
    /\ Pending45 /\ f.write.errors < 2
    /\ f' = [f EXCEPT !.write.errors = @ + 1, !.write.replayError = @ \/ Reopened]
RepeatFinalize ==
    /\ ~Reopened /\ Pending45 /\ f.write.errors > 0 /\ ~f.write.repeated
    /\ Ancestor(c.cuts[4], f.blocks) /\ Within(45,c.cuts[4]) /\ f.ready
    /\ f' = [f EXCEPT !.write.repeated = TRUE]
EmptyCommit ==
    /\ Reopened /\ ~Pending45 /\ ~f.write.empty
    /\ f' = [f EXCEPT !.write.empty = TRUE]
StorageWork == CommitStorage /\ (FailWrite \/ RepeatFinalize \/ EmptyCommit)

StorageSafety ==
    /\ f.write # NewWrite =>
         /\ CommitStorage /\ Decided = 45 /\ ExecutionHead = 45 /\ f.finalized45
         /\ f.write.errors \in 0..2 /\ s.evidence = "none" /\ ~c.revoked
         /\ f.write.repeated => f.write.errors > 0
         /\ f.write.empty => Reopened
         /\ f.write.replayError => Reopened /\ s.replay.path = "live" /\ f.write.errors > 0
    /\ CommitStorage /\ f.finalized45 =>
         /\ Applied \in {44,45} /\ inbox.generation = 0
         /\ Applied = 44 /\ ~Pending45 => Reopened /\ s.replay.stage \in {"open","started"}
         /\ Pending45 => ENABLED ((Commit45 \/ ReplayCommit) /\ UNCHANGED s)
StorageOrder ==
    /\ f'.write # f.write =>
         /\ CommitStorage /\ UNCHANGED <<c, s, chain, inbox>>
         /\ f' = [f EXCEPT !.write = f'.write]
         /\ CASE f'.write.errors # f.write.errors ->
                   /\ Pending45 /\ Pending45' /\ f.write.errors < 2
                   /\ f'.write = [f.write EXCEPT !.errors = @ + 1, !.replayError = @ \/ Reopened]
              [] f'.write.empty # f.write.empty ->
                   /\ Reopened /\ ~Pending45 /\ f'.write = [f.write EXCEPT !.empty = TRUE]
              [] OTHER -> Pending45 /\ ~Reopened /\ f'.write = [f.write EXCEPT !.repeated = TRUE]
    /\ CommitStorage /\ Applied' = 45 /\ Applied = 44 => Pending45 /\ UNCHANGED f.write
    /\ CommitStorage /\ ~Reopened /\ Reopened' => ~Pending45' /\ UNCHANGED f
StorageProgress == (CommitStorage /\ f.write.errors > 0) ~> (Applied = 45)

NoPendingWrite == ~(f.write.errors = 1 /\ Pending45 /\ ~Reopened)
NoDirectRetry == ~(f.write.errors = 1 /\ Applied = 45 /\ ~Reopened /\ ~f.write.repeated)
NoRepeatedWrite == ~(f.write.errors = 2 /\ Applied = 45 /\ f.write.repeated /\ ~Reopened)
NoLostPending == ~(f.write.errors > 0 /\ f.write.empty /\ Applied = 44)
NoReplayWrite == ~(f.write.replayError /\ Applied = 45)
NoColdAfterRepeat == ~(f.write.repeated /\ s.replay.path = "live" /\ Applied = 45)
NoReopenAfterSave == ~(f.write.errors > 0 /\ f.write.empty /\ s.replay.path = "saved")

ReplaySafety ==
    /\ Reopened =>
         /\ Replay45 /\ Decided = 45 /\ f.finalized45 /\ s.precommit45 = "block"
         /\ s.phase \in {"checking","halted"} /\ ~CanSign(46)
         /\ s.stores = "same" /\ s.launch \in {"reopening","replaying","exited"}
         /\ (s.replay.stage = "open") <=> (s.launch = "reopening")
         /\ (s.replay.stage = "open") <=> (s.replay.path = "none")
         /\ s.replay.key => c.matched.height = 42 /\ s.launch # "reopening"
         /\ c.matched # Unmatched => c.matched = c.included
         /\ s.replay.path = "saved" \/ s.replay.stage = "done" => Applied = 45
         /\ s.replay.path = "live" /\ s.replay.stage = "started" => Applied = 44
    /\ ~Reopened => s.replay = NewSigner.replay
ReplayOrder ==
    /\ ~Reopened /\ Reopened' =>
         /\ s.phase = "live" /\ f.finalized45 /\ UNCHANGED <<f,chain,s.step>>
         /\ s'.replay.stage = "open" /\ c'.matched = Unmatched /\ ~Trusted'
    /\ Reopened =>
         /\ Reopened' /\ UNCHANGED <<chain, s.step, s.precommit45>>
         /\ s.replay # s'.replay =>
              /\ s.phase = "checking" /\ UNCHANGED <<f,c>>
              /\ CASE s.replay.stage = "open" ->
                      /\ s'.replay.stage = "started" /\ s'.replay.key = Matched
                      /\ s'.replay.path = IF Applied = 44 THEN "live" ELSE "saved"
                   [] s.replay.stage = "started" ->
                      s'.replay = [s.replay EXCEPT !.stage = "response"]
                   [] s.replay.stage = "response" ->
                      Applied = 45 /\ s'.replay = [s.replay EXCEPT !.stage = "done"]
                   [] OTHER -> FALSE
ReplayProgress ==
    /\ Reopened ~> (s.replay.stage = "done" \/ s.phase = "halted")
    /\ Reopened ~> (Trusted \/ s.phase = "halted")
    /\ (Reopened /\ c.foreign /\ ~Trusted) ~> (Trusted \/ s.phase = "halted")
    /\ (Reopened /\ inbox.generation = 1) ~> (s.phase = "halted")
    /\ (s.launch = "replaying" /\ s.phase = "halted") ~> (s.launch = "exited")
============================================================================
