------------------------- MODULE ParentReplaySteps -------------------------
EXTENDS Finalization

\* CONS-3.1-9. Comet saved 45 before the ABCI worker lost its parent.
\* Its state is still at 44. Info selects the first parent for replay.
\* Keep the disk prefix separate from the new worker's in-memory cursor.
Redo == f.redo
RedoHead == Redo.start + Len(Redo.blocks)
RedoPending ==
    IF Redo.executed > RedoHead /\ (Redo.executed < 45 \/ f.finalized45)
    THEN Redo.executed ELSE 0
RedoFloor == IF Applied = 45 THEN c.cuts[4].height ELSE c.cuts[3].height
ReplayCut == Redo.cut
Restarted == ReplayCut.height # 0 /\ Redo.stage # "stopped"

OpenAt(h) ==
    f' = [f EXCEPT !.redo.stage = "running", !.redo.start = h,
                   !.redo.executed = h, !.redo.blocks = <<>>]
StartRedo ==
    /\ Redo.stage = "idle"
    /\ OpenAt(Resume.reported)

\* Fail one handshake at Commit, before the call or after its reply.
\* Comet still holds state 44. ExecCommitBlock does not save a response
\* at 43 or 44. The block executor saves the response at 45 before Commit.
StopRedo ==
    /\ ReplayRestart /\ ReplayCut.height = 0 /\ Redo.executed \in 43..45
    /\ RedoPending # 0 \/ RedoHead = Redo.executed
    /\ \E lost \in BOOLEAN :
         f' = [f EXCEPT !.redo.stage = "stopped",
                        !.redo.cut = [height |-> Redo.executed, after |-> RedoPending = 0, lost |-> lost]]
ReopenRedo ==
    /\ Redo.stage = "stopped"
    /\ LET tip == IF ReplayCut.lost THEN Redo.executed - 1 ELSE Redo.executed
           held == RedoFloor..Applied \cap 42..tip
       IN \E h \in held : (\A k \in held : k <= h) /\ OpenAt(h)

\* The cold EL execution has one successful payload and forkchoice.
\* For a retained height, FinalizeBlock returns in this same step.
RedoExecute ==
    /\ Redo.executed = RedoHead /\ RedoHead < Decided
    /\ LET i == RedoHead - 40
           cut == c.cuts[i]
       IN Ancestor(cut, SubSeq(f.blocks, 1, i-1)) /\ Within(RedoHead + 1, cut)
    /\ f' = [f EXCEPT !.redo.executed = @ + 1]
RedoCommit ==
    /\ RedoPending # 0
    /\ LET advanced == [Redo EXCEPT !.blocks = Append(@,chain[RedoPending - 41])]
       IN IF RedoPending > Applied THEN PersistWith(advanced)
          ELSE f' = [f EXCEPT !.redo = advanced]
RedoWork ==
    /\ ParentReplay /\ Resume.stage = "aligned"
    /\ \/ StartRedo \/ ReopenRedo
       \/ /\ Redo.stage = "running"
          /\ \/ RedoExecute \/ RedoCommit \/ StopRedo
             \/ Reexecuted45 /\ ~f.finalized45 /\ Record45
             \/ /\ RedoHead = 45 /\ (~ReplayRestart \/ Restarted)
                /\ f' = [f EXCEPT !.redo.stage = "saved"]
       \/ Redo.stage = "saved" /\ f' = [f EXCEPT !.redo.stage = "checked"]

\* Earlier heights have durable states from the original run, even
\* before their replay Commit. Only 45 requires a first successful save.
ExpectedRestart ==
    CASE ReplayCut.lost -> ReplayCut.height - 1
      [] ReplayCut.height = 45 /\ ~ReplayCut.after -> 44
      [] OTHER -> ReplayCut.height
RedoSafety ==
    /\ Redo.stage = "idle" => Redo = NewRedo
    /\ Redo.stage # "idle" =>
         /\ ParentReplay /\ ParentOffline /\ Resume.stage = "aligned"
         /\ Redo.stage \in {"running","stopped","saved","checked"}
         /\ Resume.reported \in 42..44 /\ RedoHead \in Redo.start..Applied
         /\ Redo.start = IF Restarted THEN ExpectedRestart ELSE Resume.reported
         /\ Redo.blocks = SubSeq(f.blocks, Redo.start - 40, RedoHead - 41)
         /\ Redo.executed \in RedoHead..(RedoHead+1) /\ Redo.executed <= 45
         /\ RedoPending # 0 => RedoPending = RedoHead + 1 /\ RedoPending = Redo.executed
         /\ RedoFloor = (IF Applied = 45 THEN 42 ELSE 40)
         /\ Redo.stage \in {"saved","checked"} =>
              RedoHead = 45 /\ RedoPending = 0 /\ (~ReplayRestart \/ Restarted)
         /\ ReplayCut.height # 0 => ReplayRestart /\ ReplayCut.height \in 43..45 /\ Resume.reported = 42
         /\ Redo.stage = "stopped" =>
              /\ ReplayCut.height = Redo.executed /\ ReplayCut.after = (RedoPending = 0)
              /\ Applied = (IF ReplayCut.height = 45 /\ ReplayCut.after THEN 45 ELSE 44)
              /\ f.finalized45 = (ReplayCut.height = 45)
         /\ Applied = 45 /\ RedoHead < 45 =>
              Restarted /\ ReplayCut.height = 45 /\ ReplayCut.after /\ ReplayCut.lost /\ RedoHead = 44
         /\ Redo.start = 45 => Redo.executed = 45 /\ Redo.blocks = <<>>
RedoOrder ==
    /\ Redo' # Redo =>
         /\ ParentReplay /\ Resume.stage = "aligned"
         /\ f' = [f EXCEPT !.redo = Redo', !.blocks = f'.blocks]
         /\ f.blocks' # f.blocks => RedoPending = 45 /\ RedoHead' = 45
         /\ Redo.stage # "checked"
         /\ ReplayCut' # ReplayCut => ReplayCut.height = 0 /\ Redo'.stage = "stopped"
         /\ Redo.stage \in {"idle","stopped"} =>
              /\ Redo'.stage = "running" /\ RedoPending' = 0 /\ Redo'.blocks = <<>>
              /\ Redo'.executed = Redo'.start /\ UNCHANGED f.blocks
         /\ Redo.stage = "saved" => Redo' = [Redo EXCEPT !.stage = "checked"]
         /\ Redo.stage = "running" =>
              /\ Redo'.stage \in {"running","stopped","saved"} /\ UNCHANGED Redo.start
              /\ Redo'.stage = "stopped" =>
                   /\ Redo' = [Redo EXCEPT !.stage = "stopped", !.cut = ReplayCut']
                   /\ UNCHANGED f.blocks
              /\ Redo'.executed # Redo.executed =>
                   Redo.executed = RedoHead /\ Redo'.executed = RedoHead + 1
    /\ ParentReplay /\ Resume.stage = "aligned" =>
         /\ Redo.stage = "running" =>
              /\ RedoHead' # RedoHead =>
                   RedoPending = RedoHead + 1 /\ RedoHead' = RedoPending /\ RedoPending' = 0
              /\ RedoPending = 45 /\ RedoPending' = 0 => Applied' = 45
              /\ Redo'.stage = "saved" => RedoHead = 45
         /\ Redo.stage = "checked" => UNCHANGED f
RedoProgress ==
    (ParentReplay /\ Decided = 45) ~> (Redo.stage = "checked" /\ Applied = 45)

NoPrefixCommit == ~(Redo.stage = "running" /\ RedoHead = 43 /\ Len(Redo.blocks) = 1)
NoReplayPending == ~(Reexecuted45 /\ RedoPending = 45 /\ RedoFloor = 40)
NoReplayPrune == ~(Reexecuted45 /\ Applied = 45 /\ RedoFloor = 42 /\ Redo.stage = "running")
NoThreeReplayed == ~(Redo.stage = "checked" /\ Resume.reported = 42)
NoTwoReplayed == ~(Redo.stage = "checked" /\ Resume.reported = 43)
NoOneReplayed == ~(Redo.stage = "checked" /\ Resume.reported = 44)
NoDelayedRedo == ~(Redo.stage = "checked" /\ cfg.parent = "delayed" /\ Resume.layout = "pruned")

NoRetainedBeforeCommit == ~(Restarted /\ ReplayCut.height = 43 /\ ~ReplayCut.after /\ Redo.start = 43)
NoRepeatPrefix == ~(Restarted /\ ReplayCut.height = 43 /\ ReplayCut.after /\ RedoPending = 43)
NoKeepPrefix == ~(Restarted /\ ReplayCut.height = 44 /\ ReplayCut.after /\ Redo.start = 44)
NoLostPrefix == ~(Restarted /\ ReplayCut.height = 44 /\ ~ReplayCut.after /\ RedoPending = 44)
NoRepeatFinal == ~(Restarted /\ ReplayCut.height = 45 /\ ~ReplayCut.after /\ RedoPending = 45)
NoUseSaved == ~(Redo.stage = "saved" /\ Redo.start = 45 /\ Redo.blocks = <<>>)
NoRedoAfterPersist == ~(Restarted /\ Applied = 45 /\ RedoPending = 45 /\ RedoFloor = 42)
NoRestartChecked == ~(Restarted /\ Redo.stage = "checked" /\ Len(Redo.blocks) = 3)
===========================================================================
