---------------------------- MODULE Execution ----------------------------
EXTENDS Proposal

\* RECOV-8-6a. One decided block. ExecutionRetry keeps its parent and
\* supplies at most two transient replies. ParentRecovery also permits
\* an inconclusive parent read before loss. "other" has the right number but a
\* different hash. The probe can see a new answer on the next iteration.
NewEngine == [stage |-> "idle", cold |-> FALSE, faults |-> <<>>, probe |-> "none"]
Engine == f.engine
\* Engine records the failed live attempt. A new worker must execute
\* the stored block itself before it can finalize the same decision.
Reexecuted45 == ParentReplay /\ ParentOffline /\ f.redo.executed = 45
\* A saved response survives a second restart even if the EL loses 45.
SavedResponse45 == ReplayRestart /\ f.redo.cut.height = 45
ExecutionReady == Engine.stage \in {"updated","confirmed"} \/ Reexecuted45

\* A cached proposal first disappears from the EL. Each subsequent
\* payload SYNCING triggers a read of the committed parent.
ParentScript ==
    IF cfg.parent = "delayed" THEN <<"forkSync","payloadSync","payloadSync">>
    ELSE <<"forkSync","payloadSync">>
ParentReply ==
    IF cfg.parent = "delayed"
    THEN IF Len(Engine.faults) = 2 THEN "unavailable" ELSE "missing"
    ELSE cfg.parent
ValidReply == ~ParentRecovery \/ Engine.faults = ParentScript
BeginExecution ==
    /\ Engine.stage = "idle"
    /\ \E cold \in BOOLEAN :
         /\ ParentRecovery => ~cold
         /\ f' = [f EXCEPT !.engine.cold = cold,
                           !.engine.stage = IF cold THEN "payload" ELSE "forkchoice"]
TransientReply(reply, next) ==
    /\ IF ParentRecovery
       THEN Len(Engine.faults) < Len(ParentScript) /\ reply = ParentScript[Len(Engine.faults) + 1]
       ELSE Len(Engine.faults) < 2
    /\ f' = [f EXCEPT !.engine.faults = Append(@, reply), !.engine.stage = next]
EngineWork ==
    \/ BeginExecution
    \/ /\ Engine.stage = "payload"
       /\ \/ ValidReply /\ f' = [f EXCEPT !.engine.stage = "forkchoice"]
          \/ TransientReply("payloadSync", "parent")
          \/ TransientReply("payloadError", "payload")
    \/ /\ Engine.stage = "parent"
       /\ ParentReply \in {"held","unavailable"}
       /\ f' = [f EXCEPT !.engine.stage = "payload"]
    \/ /\ Engine.stage = "forkchoice"
       /\ \/ ValidReply /\ f' = [f EXCEPT !.engine.stage = "updated"]
          \/ TransientReply("forkSync", "payload")
          \/ TransientReply("forkError", "canonical")
    \/ /\ Engine.stage = "canonical"
       /\ \E answer \in {"missing","other","same"} :
            f' = [f EXCEPT !.engine.probe = answer,
                           !.engine.stage = IF answer = "same" THEN "confirmed" ELSE "forkchoice"]

EngineSafety ==
    /\ Len(Engine.faults) <= (IF ParentRecovery /\ cfg.parent = "delayed" THEN 3 ELSE 2)
    /\ Engine # NewEngine => ExecutionRetry /\ Decided = 45 /\ (Trusted \/ ParentOffline)
    /\ ExecutionRetry /\ f.finalized45 => ExecutionReady \/ SavedResponse45
    /\ (Engine.stage = "confirmed") = (Engine.probe = "same")

\* Check each edge independently of the API actions. A failed payload
\* needs a parent read only on SYNCING. A failed forkchoice needs either
\* a new payload or a read of the decided height, never an early Commit.
EngineOrder ==
    /\ ExecutionRetry /\ ~f.finalized45 /\ f'.finalized45 => ExecutionReady
    /\ Engine' # Engine =>
         /\ UNCHANGED <<chain, c, s>> /\ f' = [f EXCEPT !.engine = Engine']
         /\ Applied = 44 /\ ~f.finalized45 /\ ~ExecutionReady
         /\ Engine.stage # "idle" => UNCHANGED Engine.cold
         /\ Engine.stage # "canonical" => UNCHANGED Engine.probe
         /\ LET step == <<Engine.stage, Engine'.stage>> IN
              IF Engine'.faults = Engine.faults THEN
                 CASE Engine.stage = "idle" ->
                          Engine'.stage = IF Engine'.cold THEN "payload" ELSE "forkchoice"
                   [] Engine.stage = "canonical" ->
                          Engine'.stage = IF Engine'.probe = "same" THEN "confirmed" ELSE "forkchoice"
                   [] OTHER -> step \in {<<"parent","payload">>, <<"payload","forkchoice">>,
                                         <<"forkchoice","updated">>}
              ELSE \E r \in {"payloadSync","payloadError","forkSync","forkError"} :
                     /\ Engine'.faults = Append(Engine.faults, r)
                     /\ step = CASE r = "payloadSync" -> <<"payload","parent">>
                                 [] r = "payloadError" -> <<"payload","payload">>
                                 [] r = "forkSync" -> <<"forkchoice","payload">>
                                 [] r = "forkError" -> <<"forkchoice","canonical">>
EngineProgress == (ExecutionRetry /\ Decided = 45) ~> (Applied = 45 \/ ParentOffline)
============================================================================
