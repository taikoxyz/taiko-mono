-------------------------- MODULE Finalization --------------------------
EXTENDS Rotation

\* Local application has its own block sequence, including the identity at 42.
NewWrite == [errors |-> 0, repeated |-> FALSE, empty |-> FALSE, replayError |-> FALSE]
NewRedo == [stage |-> "idle", start |-> 0, blocks |-> <<>>, executed |-> 0,
            cut |-> [height |-> 0, after |-> FALSE, lost |-> FALSE]]
NewFinalization ==
    [blocks |-> <<>>, received |-> "none", ready |-> cfg.elReady,
     gate |-> "unchecked", waited |-> FALSE, selection |-> "idle",
     late |-> FALSE, author |-> "pending", build44 |-> "none", write44 |-> "idle",
     votes |-> [h \in 43..VoteEnd |-> {}], afterDecision |-> [h \in 43..VoteEnd |-> "none"],
     precommits |-> [h \in 43..VoteEnd |-> {}], finalized45 |-> FALSE, keys45 |-> "idle", write |-> NewWrite,
     engine |-> NewEngine, resume |-> NewResume, seats |-> InitialSeats, redo |-> NewRedo]

Deliver ==
    /\ Decision # "none" /\ f.received = "none"
    /\ cfg.b42 > 0 \/ Learned
    /\ f' = [f EXCEPT !.received = Decision]
RestoreEL ==
    \* A consumes the EL result only after resolving the decided anchor.
    /\ f.gate = "confirmed" /\ ~f.ready
    /\ f' = [f EXCEPT !.ready = TRUE, !.late = (Decided >= 43)]

\* Judge the decided block, even if A prevoted nil. An inconclusive
\* read keeps FinalizeBlock open while other voters can continue.
CheckAnchor ==
    /\ Learned /\ f.gate \in {"unchecked","waiting"}
    /\ LET result == Verdict(Decision) IN
         /\ f.gate # result
         /\ f' = [f EXCEPT !.gate = result, !.waited = @ \/ result = "waiting"]

\* At 42 the EL has made X canonical before the H+2 signer choice.
\* The response stays pending until Apply commits it. Only the cold
\* fallback path needs an external list after that forkchoice update.
Select44 ==
    /\ KeyScenario /\ f.gate = "confirmed" /\ f.ready /\ Applied = 41
    /\ f.selection \in {"idle", "available"}
    /\ f' = [f EXCEPT !.selection = ChooseSet(cfg.exercise = "candidate",
                                            p.prefetched \/ f.selection = "available")]
ReceiveList ==
    /\ f.selection = "waiting"
    /\ f' = [f EXCEPT !.selection = "available"]

\* With no prefetch at 42, a second cold candidate at 43 leaves the
\* inherited list absent. A's first build at 44 yields a placeholder.
\* Empty rounds stutter until the own L1 serves the list on a retry.
PrepareInherited ==
    /\ ColdCandidate /\ Decided = 43 /\ CanSign(44) /\ f.build44 \in {"none","lost"}
    /\ f' = [f EXCEPT !.build44 = "empty"]
RetryInherited ==
    /\ f.build44 = "empty" /\ CanSign(44)
    /\ f' = [f EXCEPT !.build44 = "ready"]

\* A restart loses the cache and any uncommitted response. A decided
\* block is replayed cold with the same usable candidate at 44. This
\* needs neither a fresh list nor an installed signing key.
ForgetBuild ==
    IF KeyRestart /\ Applied = 43
    THEN f' = [f EXCEPT !.build44 = "lost",
                        !.write44 = IF @ = "pending" THEN "replay" ELSE @]
    ELSE UNCHANGED f
FinalizeInherited ==
    /\ KeyRestart /\ Decided = 44 /\ Applied = 43 /\ f.write44 \in {"idle","replay"}
    /\ f' = [f EXCEPT !.write44 = "pending"]

\* Only the restart fixtures separate FinalizeBlock from Commit at 44.
Apply ==
    /\ s.cleanup # "pending"
    /\ ~KeyScenario \/ SelectionReady
    /\ f.gate = "confirmed" /\ f.ready /\ Applied < Decided
    \* Height 45 has a separate pending response and Commit below.
    /\ Applied < 44 \/ (RosterRun /\ Applied = 45)
    /\ LET cut == c.cuts[Len(f.blocks) + 1]
       IN Ancestor(cut, f.blocks) /\ Within(Applied + 1, cut)
    /\ LET next == [f EXCEPT !.blocks = Append(@, chain[Len(@) + 1])] IN
         IF KeyRestart /\ Applied = 43
         THEN /\ f.write44 = "pending"
              /\ f' = [next EXCEPT !.write44 = "idle", !.seats = AdvanceSeats(44),
                                   !.build44 = IF @ = "ready" THEN "stored" ELSE @]
         ELSE f' = next

\* The Go comparison supplies proposer agreement as a boundary input.
\* A rejects a proposal signed by an unexpected author. The timeout is
\* a separate signing opportunity after the key is installed.
RejectAuthor ==
    /\ WrongAuthor /\ Decided = 43 /\ Applied = 43
    /\ s.phase = "live" /\ f.author = "pending"
    /\ f' = [f EXCEPT !.author = "rejected"]
PrevoteNil ==
    /\ f.author = "rejected" /\ Decided = 43 /\ CanSign(44)
    /\ f' = [f EXCEPT !.author = "nil"]

\* The sole proposer needs a newer anchor to build 45. In this fixture
\* the included L1 state is final at preparation, even when the separate
\* trust worker has not read it. A placeholder leads to a nil prevote.
SignProposal45 ==
    /\ FirstVote /\ s.prepare45 = "none" /\ Power(45).A > 0 /\ CanSign(45)
    /\ LET cut == c.included
           \* The new generation also has a stale checkpoint. Selection
           \* checks the generation before testing the height limit.
           result == IF inbox.generation # s.domain THEN "superseded"
                     ELSE IF Within(45,cut) THEN "envelope" ELSE "back_pressure"
       IN s' = [s EXCEPT !.prepare45 = result]

\* The only envelope in this fixture carries the still-canonical landing
\* at 42. Recovery changes the generation but leaves this checkpoint fixed.
Process45 ==
    /\ s.phase = "live" /\ s.prepare45 # "none" /\ s.verdict45 = "none"
    /\ LET accepted == s.prepare45 = "envelope" /\ Ancestor(c.included, f.blocks)
       IN s' = [s EXCEPT !.verdict45 = IF accepted THEN "accept" ELSE "reject"]

FirstPrevote ==
    /\ s.verdict45 # "none" /\ s.vote45 = "none" /\ (CanSign(45) \/ LocalVoteWindow)
    /\ s' = [s EXCEPT !.vote45 = IF s.verdict45 = "accept" THEN "block" ELSE "nil"]

\* A owns all the power at 45. Delivery of its own prevote is enough
\* to sign a precommit. A nil quorum stops at the precommit wait.
Precommit45 ==
    /\ ExitRun /\ s.precommit45 = "none"
    /\ s.vote45 = "nil" \/ ((CommitRefresh \/ CheckpointExit) /\ s.vote45 = "block")
    /\ (CanSign(45) \/ LocalVoteWindow) /\ Quorum(45, {"A"})
    /\ s' = [s EXCEPT !.precommit45 = s.vote45]

\* The local consensus loop consumes the queued block precommit.
\* Its decision precedes both ABCI calls. A worker halt can cut the
\* local sequence short, even with the signed message on disk.
Decide45 ==
    /\ CommitRefresh /\ s.phase = "live" /\ Decided = 44
    /\ s.precommit45 = "block" /\ Quorum(45, {"A"})
    /\ chain' = Append(chain, 45) /\ UNCHANGED f
CanFinalize45 ==
    /\ s.phase = "live" /\ Decided = 45 /\ ~f.finalized45
    /\ (Handover \/ RosterRun \/ s.verdict45 = "accept") /\ f.ready
    /\ Ancestor(c.cuts[4], f.blocks) /\ Within(45, c.cuts[4])
Record45 == f' = [f EXCEPT !.finalized45 = TRUE]
Finalize45 ==
    /\ CanFinalize45 /\ (~ExecutionRetry \/ ExecutionReady)
    /\ IF Handover THEN Select47 ELSE Record45
PersistWith(redo) ==
    /\ f.finalized45 /\ Applied = 44
    /\ f' = [f EXCEPT !.blocks = Append(@, chain[4]), !.redo = redo, !.seats = AdvanceSeats(45)]
Persist45 == PersistWith(f.redo)
Commit45 ==
    /\ s.phase = "live"
    /\ IF RotationCrash /\ InterruptHeight = 45 THEN InterruptRotation ELSE Persist45

\* In the retained 1+3 roster A can be two heights behind B. The
\* local loop processes a proposal or a commit at Applied+1. A block
\* vote sent after B decides cannot change B's saved commit.
RetainedMinority == cfg.h43 = [A |-> 1, B |-> 3] /\ cfg.b44 = 3
VoteHeight(v) == IF v = "A" /\ RetainedMinority THEN Applied + 1 ELSE Decided + 1
\* The two fresh rounds start together after catch-up. B still has
\* quorum alone. No subsequent late vote revises a completed round.
VotingAt(h) == h \in 43..VoteEnd /\ (h <= 44 \/ Applied = Decided)
Prevote(v) ==
    LET h == VoteHeight(v)
    IN  /\ VotingAt(h)
        /\ Power(h)[v] > 0
        /\ Within(h, IF h <= Decided THEN c.cuts[h - 41] ELSE c.candidate)
        /\ IF v = "B" THEN f.received # "none" ELSE CanSign(h)
        /\ v = "A" /\ h = 44 => ~WrongAuthor /\ CanBuild44
        /\ v = "A" => f.afterDecision[h] # "nil"
        /\ v \notin f.votes[h]
        /\ f' = [f EXCEPT !.votes[h] = @ \cup {v}]

\* Expose a crash between the file write and the outgoing precommit.
PersistPrecommit ==
    /\ cfg.exercise = "restart" /\ Decided = 43 /\ CanSign(44)
    /\ Saved = 1 /\ "A" \in f.votes[44] /\ Quorum(44, f.votes[44])
    /\ s' = [s EXCEPT !.step[s.domain] = 2]

\* After revocation no new local vote goes out. A quorum already sent
\* can still decide independently of this process.
Precommit(v) ==
    LET h == VoteHeight(v)
    IN  /\ VotingAt(h)
        /\ Quorum(h, f.votes[h])
        /\ v \in (f.votes[h] \ f.precommits[h])
        \* Only A sees the full block quorum in WalReplay's first round.
        /\ WalMode /\ h = 44 => v = "A"
        /\ v = "B" \/ CanSign(h)
        /\ v = "A" /\ h = 44 /\ cfg.exercise = "restart" =>
             Saved = 2 /\ (s.restartStep # 2 \/ s.reply = "saved")
        /\ f' = [f EXCEPT !.precommits[h] = @ \cup {v},
                           !.afterDecision[h] = IF h <= Decided THEN "block" ELSE @]

\* The deciding precommit arrives first. With no proposal or prevotes
\* at this height A signs nil and waits for the parts. A nil signature
\* is local evidence and contributes nothing to the block quorum.
CommitBeforeParts ==
    /\ RetainedMinority
    /\ LET h == Applied + 1 IN
        /\ h \in 43..44 /\ h <= Decided /\ CanSign(h)
        /\ "A" \notin f.votes[h] /\ f.afterDecision[h] = "none"
        /\ Quorum(h, f.precommits[h])
        /\ f' = [f EXCEPT !.afterDecision[h] = "nil"]

DecideLater ==
    /\ Decided >= 42 /\ Decided < VoteEnd
    /\ Within(Decided + 1, c.candidate)
    /\ Quorum(Decided + 1, f.precommits[Decided + 1])
    /\ chain' = Append(chain, Decided + 1)
    /\ UNCHANGED f
FinalizeWork ==
    \/ DecideLater \/ Decide45 \/ RotationWork
    \/ /\ Deliver \/ CheckAnchor \/ Select44 \/ PrepareInherited \/ FinalizeInherited
          \/ Apply \/ Request45 \/ Finalize45 \/ Commit45
          \/ (ExecutionRetry /\ CanFinalize45 /\ EngineWork)
          \/ Prevote("A") \/ Prevote("B") \/ CommitBeforeParts
          \/ RejectAuthor \/ PrevoteNil \/ Precommit("A") \/ Precommit("B")
       /\ UNCHANGED chain

\* Literal voter sets are independent of Power and Quorum.
Sufficient(h, voters) ==
    IF h = 43 THEN IF Recovered THEN voters = {"A"}
                   ELSE IF cfg.h43.A = 0 THEN voters = {"B"}
                   ELSE IF cfg.h43.B = 2 THEN voters = {"A","B"}
                   ELSE "B" \in voters
    ELSE IF WalMode THEN voters = {"A","B"}
    ELSE CASE cfg.b44 = 0 -> voters = {"A"}
           [] cfg.b44 = 2 -> voters = {"A","B"}
           [] cfg.b44 = 3 -> "B" \in voters
FinalSafety ==
    /\ f.selection # "idle" => KeyScenario /\ Decision = "X" /\ f.gate = "confirmed" /\ f.ready
    /\ f.selection \in {"waiting","available"} =>
        /\ cfg.exercise = "fallback" /\ p.first.value = "nil" /\ Applied = 41
        /\ "A" \notin f.votes[43] \cup f.votes[44]
    /\ SelectionReady => f.selection = cfg.exercise
    /\ KeyScenario /\ Applied >= 42 => SelectionReady
    /\ f.build44 # "none" => ColdCandidate /\ Applied >= 43
    /\ ColdCandidate /\ f.build44 \notin {"ready","stored"} =>
         \/ Decided <= 43 /\ f.votes[44] = {} /\ f.precommits[44] = {}
         \/ cfg.keyRestart = "pending" /\ s.restartStep = 2 /\ f.build44 = "lost"
    /\ f.write44 # "idle" => KeyRestart /\ Applied = 43 /\ Decided = 44
    /\ f.write44 = "replay" => f.build44 = "lost"
    /\ f.build44 = "lost" => KeyRestart /\ s.stores = "same"
    /\ f.build44 = "stored" <=> (KeyRestart /\ Applied >= 44 /\
                                  ~(cfg.keyRestart = "pending" /\ s.stores = "same"))
    /\ KeyRestart /\ s.stores # "running" =>
         /\ s.stores = "same"
         /\ CASE cfg.keyRestart = "cache" -> s.restartStep = 0 /\ (~Trusted => f.build44 = "lost")
              [] cfg.keyRestart = "pending" -> s.restartStep = 2 /\ f.build44 = "lost" /\ Decided >= 44
              [] OTHER -> s.restartStep = 2 /\ Applied >= 44
    /\ Decided \in 41..(IF Rotating THEN RotationTip ELSE IF RosterRun THEN 46 ELSE 45)
    /\ Applied <= Decided
    /\ RosterRun => \A h \in 45..46 :
         /\ f.afterDecision[h] = "none"
         /\ f.votes[h] # {} => Applied >= h-1 /\ c.final.height >= h-4
         /\ Decided >= h => c.cuts[h-41].height = h-4
    /\ Decided = 45 =>
         /\ chain[4] = 45
         /\ IF RosterRun THEN c.cuts[4].el = "e41"
            ELSE IF Handover THEN c.cuts[4] = c.cuts[3]
            ELSE /\ CommitRefresh /\ s.precommit45 = "block"
                 /\ c.cuts[4].height = 42 /\ c.cuts[4].el = <<0,"X">>
    /\ f.finalized45 => Decided >= 45 /\ (Handover \/ RosterRun \/ s.verdict45 = "accept")
    /\ HandoverSafety /\ RotationSafety
    /\ Applied >= 45 => f.finalized45
    /\ Applied >= 41 \/ (Joining /\ Applied \in {0,37,38,39,40} /\ f.blocks = <<>>)
    \* With A alone at 42, B can only receive the commit through A.
    /\ cfg.b42 = 0 /\ ~Learned => f = NewFinalization /\ Decided <= 42
    /\ f.blocks = SubSeq(chain, 1, Len(f.blocks))
    /\ Applied >= 42 => Learned /\ f.ready /\ f.gate = "confirmed"
    /\ f.received # "none" => f.received = Decision
    /\ f.votes[43] \subseteq IF Recovered THEN {"A"}
                             ELSE IF cfg.h43.A = 1 THEN {"A","B"} ELSE {"B"}
    /\ "B" \in f.votes[43] => f.received # "none"
    /\ f.votes[44] \subseteq {"A","B"}
    /\ f.author # "pending" => cfg.join = "legacyRPC" /\ Applied >= 43
    /\ cfg.join = "legacyRPC" => "A" \notin f.votes[44]
    /\ Nil44 => Saved = 1 /\ "A" \notin f.precommits[44]
    /\ RoundShort => Decided = 43 /\ f.precommits[44] = {}
    /\ cfg.b44 = 0 => "B" \notin f.votes[44]
    /\ \A h \in 43..VoteEnd :
         /\ f.afterDecision[h] # "none" =>
              /\ RetainedMinority /\ Applied >= h - 1 /\ Decided >= h
              /\ Sufficient(h, f.precommits[h] \ {"A"})
              /\ CASE f.afterDecision[h] = "nil" -> "A" \notin f.votes[h]
                   [] f.afterDecision[h] = "block" -> "A" \in f.precommits[h]
                   [] OTHER -> FALSE
         /\ f.votes[h] # {} => Decided >= h - 1
         /\ "A" \in f.votes[h] => Applied >= h - 1
         /\ f.precommits[h] \subseteq f.votes[h]
         /\ f.precommits[h] # {} => Sufficient(h, f.votes[h])
         \* WalSafety checks the second round separately from the first.
         /\ Decided >= h /\ ~(WalMode /\ h = 44) =>
              chain[h - 41] = h /\ Sufficient(h, f.precommits[h])

FinalOrder ==
    /\ HandoverOrder /\ RotationOrder
    /\ f'.selection # f.selection =>
         /\ Applied = 41 /\ Applied' = 41 /\ f.gate = "confirmed"
         /\ CASE f.selection = "idle" ->
                    f'.selection = IF cfg.exercise = "fallback" /\ ~p.prefetched
                                   THEN "waiting" ELSE cfg.exercise
              [] f.selection = "waiting" -> f'.selection = "available"
              [] OTHER -> f.selection = "available" /\ f'.selection = "fallback"
    /\ KeyScenario /\ Applied = 41 /\ Applied' = 42 => SelectionReady
    /\ f'.build44 # f.build44 =>
         /\ Applied = 43 /\ UNCHANGED <<chain,f.votes,f.precommits>>
         /\ CASE f'.build44 = "lost" -> s.stores = "running" /\ s'.stores = "same"
              [] f'.build44 = "stored" -> f.build44 = "ready" /\ Applied' = 44
              [] OTHER -> CanSign(44) /\ Decided = 43 /\
                    <<f.build44,f'.build44>> \in {<<"none","empty">>, <<"lost","empty">>, <<"empty","ready">>}
    /\ f.write44 # f'.write44 =>
         /\ UNCHANGED <<chain,f.votes,f.precommits>>
         /\ CASE f'.write44 = "replay" -> s.stores = "running" /\ s'.stores = "same"
              [] f'.write44 = "pending" -> Applied' = 43 /\ Decided = 44 /\ UNCHANGED f.build44
              [] OTHER -> Applied' = 44
    /\ KeyRestart /\ Applied = 43 /\ Applied' = 44 => f.write44 = "pending"
    /\ ColdCandidate /\ f'.votes[44] # f.votes[44] => f.build44 = "ready"
    /\ cfg.b42 = 0 /\ ~Learned => UNCHANGED f
    /\ Learned => UNCHANGED p
    /\ f.ready => f'.ready
    /\ f'.author # f.author =>
         /\ Applied = 43 /\ Decided = 43 /\ UNCHANGED f.votes
         /\ IF f.author = "pending" THEN f'.author = "rejected" /\ UNCHANGED s.step
            ELSE f.author = "rejected" /\ Nil44' /\ Saved = 0 /\ Saved' = 1
    /\ ~f.ready /\ f'.ready => f.gate = "confirmed"
    /\ f'.late /\ ~f.late => ~f.ready /\ f'.ready /\ Decided >= 43
    /\ f.received # "none" => UNCHANGED f.received
    /\ Saved' = 2 /\ Saved # 2 => Sufficient(44, f.votes[44])
    /\ Applied <= Applied' /\ Applied' <= Decided
    /\ Applied' > Applied /\ Applied >= 41 =>
         Applied' = Applied + 1 /\ Learned /\ f.ready /\ f.gate = "confirmed"
    /\ Decided' \in Decided..(Decided + 1)
    /\ Decided = 44 /\ Decided' = 45 =>
         /\ s.phase = "live" /\ UNCHANGED <<s, f>>
         /\ IF Handover \/ RosterRun THEN c'.cuts[4] = c.candidate
            ELSE s.precommit45 = "block" /\ c'.cuts[4] = c.included
    /\ f.finalized45 # f'.finalized45 =>
         /\ s.phase = "live" \/ Reexecuted45
         /\ Decided = 45 /\ Applied = 44 /\ ~f.finalized45
         /\ UNCHANGED <<s, chain, c>>
         /\ IF Handover THEN f' = [f EXCEPT !.finalized45 = TRUE, !.keys45 = Expected47]
            ELSE f' = [f EXCEPT !.finalized45 = TRUE]
    /\ Applied = 44 /\ Applied' = 45 =>
         /\ f.finalized45 /\ UNCHANGED <<s, chain, c>>
         /\ s.phase = "live" \/ Reexecuted45 \/
            (Reopened /\ s.phase = "checking" /\ s.replay.stage = "response" /\ s.replay.path = "live")
    /\ SubSeq(chain', 1, Len(chain)) = chain
    /\ \A h \in 43..VoteEnd :
        /\ f.votes[h] \subseteq f'.votes[h]
        /\ f.precommits[h] \subseteq f'.precommits[h]
        /\ f'.precommits[h] # f.precommits[h] => Sufficient(h, f.votes[h])
        /\ f'.afterDecision[h] # f.afterDecision[h] =>
             /\ f.afterDecision[h] = "none" /\ h <= Decided /\ Applied = h - 1
             /\ CanSign(h) /\ UNCHANGED <<chain, f.blocks, f.votes>>
             /\ IF f'.afterDecision[h] = "nil" THEN UNCHANGED f.precommits
                ELSE "A" \in (f'.precommits[h] \ f.precommits[h])
        /\ f.votes'[h] # f.votes[h] \/ f'.precommits[h] # f.precommits[h] =>
             /\ Decided' = Decided
             /\ h > 44 => Applied = Decided /\ Decided = h - 1
             /\ \/ h = Decided + 1
                \/ /\ h <= Decided /\ Applied = h - 1 /\ CanSign(h)
                   /\ RetainedMinority /\ f.precommits[h] = {"B"}
                   /\ UNCHANGED chain
                   /\ f'.precommits[h] # f.precommits[h] => f'.afterDecision[h] = "block"
        /\ "A" \in (f.votes'[h] \ f.votes[h]) => Applied = h - 1
        /\ "B" \in (f.votes'[h] \ f.votes[h]) => f.received # "none"

\* Independent verdicts for the two concrete headers at the same number.
WitnessAt42 == Decision = "X" \/ (Decision = "Y" /\ cfg.sameAnchor)
AnchorSafety ==
    /\ f.gate # "unchecked" => Learned
    /\ f.gate = "confirmed" /\ WitnessAt42 =>
        IF Recovered THEN view.atR = "recovery" /\ view.finalized >= 102
        ELSE view.at101 = "h101" /\ view.finalized >= 101
    /\ f.gate = "halted" => WitnessAt42 /\ view.at101 = "other" /\ view.finalized >= 101
    /\ f.gate \in {"waiting","halted"} => Applied = 41 /\ WitnessAt42
    /\ f.gate = "waiting" => f.waited
AnchorOrder ==
    /\ view.finalized >= 101 => UNCHANGED view
    /\ f.gate \in {"confirmed","halted"} => UNCHANGED f.gate
    /\ f.gate # f'.gate => Learned
    /\ f'.gate = "waiting" /\ f.gate # "waiting" => view.finalized < 101
    /\ f.gate = "waiting" /\ view.finalized < 101 => f'.gate = "waiting"
    /\ f.waited => f'.waited
    /\ f'.waited /\ ~f.waited => f'.gate = "waiting"
==========================================================================
