------------------------------ MODULE Parent ------------------------------
EXTENDS Execution

\* Applied is the newest durable app state. The first Info after
\* align_startup can report an older retained state without deleting it.
NewResume == [stage |-> "idle", layout |-> "none", scan |-> 0, reported |-> 0,
              retry |-> FALSE, filled |-> FALSE, fatal |-> FALSE]
Resume == f.resume
Layouts == {"oneBehind","pruned","twoBehind","restored","empty","unavailable","different"}
HeldTip ==
    CASE Resume.filled \/ Resume.layout = "restored" -> 44
      [] Resume.layout = "empty" -> 0
      [] Resume.layout = "twoBehind" -> 42
      [] OTHER -> 43

\* The failed FinalizeBlock produces no pending state. Freeze the
\* launcher's last observation. Only the ABCI app is restarted here.
StopOnParent ==
    /\ s.phase = "live" /\ Engine.stage = "parent"
    /\ ParentReply \in {"missing","different"}
    /\ s' = [s EXCEPT !.phase = "offline"]
    /\ f' = [f EXCEPT !.resume.stage = IF ParentReply = "missing" THEN "lost" ELSE "fatal",
                      !.resume.fatal = (ParentReply = "different")]

\* CONS-3.1-9. An absent EL needs a sync to the newest durable hash.
\* Otherwise inspect canonical headers and available state in descending
\* order, skipping retained heights above the EL head.
AlignApp ==
    \/ /\ Resume.stage = "lost"
       /\ \E layout \in Layouts :
            /\ ParentReplay => layout # "different"
            /\ ReplayRestart => layout = "twoBehind"
            /\ f' = [f EXCEPT !.resume.layout = layout, !.resume.stage = "head"]
    \/ /\ Resume.stage = "head"
       /\ f' = [f EXCEPT !.resume.scan = HeldTip,
                         !.resume.stage = IF HeldTip = 0 THEN "sync" ELSE "header"]
    \/ /\ Resume.stage = "sync"
       /\ f' = [f EXCEPT !.resume.filled = TRUE, !.resume.stage = "head"]
    \/ /\ Resume.stage = "header"
       /\ CASE Resume.layout = "unavailable" /\ ~Resume.retry ->
                  f' = [f EXCEPT !.resume.retry = TRUE, !.resume.stage = "head"]
            [] Resume.layout = "different" ->
                  f' = [f EXCEPT !.resume.fatal = TRUE, !.resume.stage = "fatal"]
            [] OTHER -> f' = [f EXCEPT !.resume.stage = "state"]
    \/ /\ Resume.stage = "state"
       /\ IF Resume.layout = "pruned" /\ Resume.scan = 43
          THEN f' = [f EXCEPT !.resume.scan = @ - 1, !.resume.stage = "header"]
          ELSE f' = [f EXCEPT !.resume.reported = Resume.scan, !.resume.stage = "aligned"]
    \/ /\ Resume.stage = "fatal" /\ Resume.fatal
       /\ f' = [f EXCEPT !.resume.stage = "blocked"]
ParentWork ==
    /\ ParentRecovery
    /\ StopOnParent \/ (ParentOffline /\ AlignApp /\ UNCHANGED s)

\* Independent expectations for the retained snapshots in this fixture.
ExpectedInfo ==
    CASE Resume.layout \in {"restored","empty"} -> 44
      [] Resume.layout \in {"oneBehind","unavailable"} -> 43
      [] Resume.layout \in {"pruned","twoBehind"} -> 42
      [] OTHER -> 0
ParentSafety ==
    /\ (Resume # NewResume) <=> ParentOffline
    /\ ParentOffline =>
         /\ Decided = 45 /\ Engine.stage = "parent"
         /\ IF f.finalized45 THEN Reexecuted45 \/ SavedResponse45 ELSE Applied = 44
         /\ ~Trusted /\ ~CanSign(45) /\ ParentReply \in {"missing","different"}
         /\ Resume.fatal <=> Resume.stage \in {"fatal","blocked"}
         /\ Resume.fatal <=> (cfg.parent = "different" \/
              (Resume.layout = "different" /\ Resume.stage \notin {"head","header"}))
         /\ Resume.filled => Resume.layout = "empty"
         /\ Resume.retry => Resume.layout = "unavailable"
         /\ Resume.stage \in {"header","state"} => Resume.scan \in 42..44
         /\ IF Resume.stage = "aligned" THEN
               /\ Resume.reported = ExpectedInfo /\ Resume.reported \in 42..Applied
               /\ (Resume.layout = "empty") <=> Resume.filled
               /\ (Resume.layout = "unavailable") <=> Resume.retry
            ELSE Resume.reported = 0
ParentOrder ==
    /\ Resume' # Resume =>
         /\ UNCHANGED <<chain, c, inbox>> /\ f' = [f EXCEPT !.resume = Resume']
         /\ Resume.stage # "idle" => UNCHANGED s
         /\ Resume.stage = "idle" =>
              /\ Engine.stage = "parent" /\ s.phase = "live"
              /\ s' = [s EXCEPT !.phase = "offline"]
              /\ Resume'.stage = IF cfg.parent = "different" THEN "fatal" ELSE "lost"
         /\ Resume'.layout # Resume.layout => Resume.stage = "lost"
         /\ Resume'.reported # Resume.reported =>
              Resume.stage = "state" /\ Resume'.reported = Resume.scan
         /\ Resume'.stage = "blocked" => Resume.stage = "fatal" /\ Resume.fatal
         /\ Resume'.filled # Resume.filled => Resume.stage = "sync" /\ Resume.scan = 0
         /\ Resume'.scan < Resume.scan =>
              Resume.stage = "state" /\ Resume.layout = "pruned" /\ Resume.scan = 43
    /\ ParentOffline =>
         /\ ParentOffline' /\ UNCHANGED <<s,chain,c,Engine>>
         /\ f.blocks' # f.blocks => Reexecuted45 /\ f.finalized45
    /\ Resume.stage \in {"blocked","aligned"} => UNCHANGED Resume
    /\ ParentRecovery /\ Engine.stage = "parent" /\ Engine' # Engine =>
         ParentReply \in {"held","unavailable"} /\ Engine'.stage = "payload"
ParentProgress ==
    /\ (ParentRecovery /\ Decided = 45 /\ cfg.parent \in {"held","unavailable"}) ~> (Applied = 45)
    /\ (ParentRecovery /\ Decided = 45 /\ cfg.parent = "different") ~> (Resume.stage = "blocked")
    /\ (ParentRecovery /\ Decided = 45 /\ Resume.stage = "idle" /\ cfg.parent \in {"missing","delayed"})
         ~> (Resume.stage = "lost")
    /\ (Resume.stage = "lost") ~> (Resume.stage \in {"aligned","blocked"})
    /\ (Resume.layout = "different") ~> (Resume.stage = "blocked")
    /\ (Resume.layout \in Layouts \ {"different"}) ~> (Resume.stage = "aligned")

NoHeldParent == ~(cfg.parent = "held" /\ ParentRecovery /\ Applied = 45)
NoUnknownParent == ~(cfg.parent = "unavailable" /\ Applied = 45)
NoParentConflict == ~(cfg.parent = "different" /\ Resume.stage = "blocked")
NoDelayedLoss == ~(cfg.parent = "delayed" /\ Resume.stage = "lost")
NoEarlierInfo == ~(Resume.layout = "oneBehind" /\ Resume.reported = 43)
NoPrunedInfo == ~(Resume.layout = "pruned" /\ Resume.reported = 42)
NoLowerTip == ~(Resume.layout = "twoBehind" /\ Resume.reported = 42)
NoRestoredHead == ~(Resume.layout = "restored" /\ Resume.reported = 44)
NoBackfilledHead == ~(Resume.filled /\ Resume.reported = 44)
NoAlignmentRetry == ~(Resume.retry /\ Resume.reported = 43)
NoAlignmentConflict == ~(Resume.layout = "different" /\ Resume.stage = "blocked")
============================================================================
