---------------------------- MODULE JoinTrace ----------------------------
EXTENDS Etna, TLC, TraceData
VARIABLE history
VARIABLES cfg2, p2, chain2, f2, view2, c2, s2, inbox2, jobs2, boot2, w2

\* The first window ends at the matched finalized target. Only advancing
\* peers need a second instance to move to the later saved height.
AfterStop == INSTANCE Etna WITH Scenario <- "FullNodeResume",
    cfg <- cfg2, p <- p2, chain <- chain2, f <- f2, view <- view2, c <- c2,
    s <- s2, inbox <- inbox2, jobs <- jobs2, boot <- boot2, w <- w2
ResumeSafety == AfterStop!Safety
Relative(h) == IF h = 0 THEN 0 ELSE h - InitialStart
\* At the origin there is no block in the first model window. Its live
\* observation follows the unmodeled successors and starts at block 1.
Earliest == IF cfg.join = "origin" THEN 1 ELSE Relative(boot.oldest)
Parent == Relative(inbox.records[cfg.base].parent)
InputsAtStart == <<Relative(ImportHeight), Parent, Relative(cfg.base)>>
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit ==
    /\ Init /\ AfterStop!Init /\ cfg.fault = "none"
    /\ IF HaltedJoin THEN cfg2.base = 41
       ELSE (AtTip /\ cfg.join \in {"origin","one","two","three","shallow","between","tip","ahead"})
             \/ cfg.join = "capable"
    /\ history = <<>> /\ Compatible

\* Observe the wait for the EL or L1, publication, each replayed block and
\* finally the authenticated target plus Comet's oldest available block.
Sample(event) ==
    LET floor == IF boot'.root = EmptyRoot THEN 0 ELSE Relative(boot'.root.height - 2)
        height == CASE event \in {1,8,9} -> 0
                    [] event = 4 -> Relative(c'.matched.height)
                    [] event = 5 -> Applied' - Applied
                    [] event = 7 -> c'.matched.height - Applied
                    [] OTHER -> Relative(Applied')
    IN InputsAtStart \o <<event, floor, Relative(boot'.root.height), height,
                          IF event \in {4,7} THEN Earliest' ELSE 0, Relative(boot'.published)>>
FirstWindow ==
    /\ ~Trusted /\ boot.stage # "reopened" /\ Next
    /\ UNCHANGED <<cfg2,p2,chain2,f2,view2,c2,s2,inbox2,jobs2,boot2,w2>>
    /\ boot'.crash = "none" /\ ~c'.waitedForRecord
    /\ cfg.join # "ahead" => UNCHANGED <<c.final, c.included, inbox>>
    \* Hold finality until the waiting app polls the included landing.
    /\ cfg.join = "ahead" /\ c'.final # c.final => Len(history) = 2
    /\ c'.matched # c.matched => s.phase \in {"checking","full"}
    /\ LET event == CASE boot.stage = "start" /\ boot'.stage = "awaitL1" -> 8
                      [] boot.stage = "awaitL1" /\ Frontier = boot.head
                         /\ c.final.height < boot.head /\ Len(history) = 1
                         /\ UNCHANGED <<c,inbox>> /\ RetryImport -> 9
                      [] boot.stage = "awaitL1" /\ boot'.stage = "inspect" -> 2
                      [] boot.stage \in {"start","waiting"} /\ boot'.stage # "awaitL1" ->
                           IF boot'.stage = "backfill" THEN 1 ELSE 2
                      [] boot.stage \in {"genesis","replay","first","landed"} /\ Applied' > Applied -> 3
                      [] Trusted' -> 4
                      [] OTHER -> 0
       IN history' = IF event = 0 THEN history ELSE Append(history, Sample(event))

\* Retain the first window's coordinates for the imported root and
\* base. The new landing can start before or at the stopped height.
ResumeSample(event) ==
    LET root == Relative(boot.root.height)
        floor == IF root = 0 THEN 0 ELSE root - 2
        \* The stopped store holds at least two successors of the
        \* first target. Only equality with the base affects publication.
        offered == ResumePublication(root, Relative(c.matched.height) + 2)
        at == IF event = 7 THEN c2'.matched.height ELSE AfterStop!Applied'
    IN InputsAtStart \o <<event, floor, root, at - 41,
                         IF event = 7 THEN Earliest ELSE 0, offered>>
SecondWindow ==
    /\ Trusted /\ UNCHANGED vars /\ ~AfterStop!Trusted /\ AfterStop!Next /\ ~c2'.waitedForRecord
    \* Supply the offline landing and its finality before any local replay.
    /\ IF AfterStop!Frontier < 43 THEN AfterStop!Frontier' = 43
       ELSE IF c2.final.height < 43 THEN c2'.final.height = 43 ELSE TRUE
    /\ LET event == CASE c2.final # c2'.final -> 5
                      [] AfterStop!Applied' > AfterStop!Applied -> 6
                      [] AfterStop!Trusted' -> 7
                      [] OTHER -> 0
       IN history' = IF event = 0 THEN history ELSE Append(history, ResumeSample(event))
\* At a halted tip there is no intervening progress to omit. Restart
\* the first node in place and require a fresh read of the same record.
HaltedRestart ==
    /\ Next /\ UNCHANGED <<cfg2,p2,chain2,f2,view2,c2,s2,inbox2,jobs2,boot2,w2>>
    /\ \/ ReopenTip /\ history' = Append(history, Sample(5))
       \/ boot.stage = "reopened" /\ ReadRecord /\ Trusted'
          /\ history' = Append(history, Sample(7))
TraceNext ==
    /\ FirstWindow \/ (IF HaltedJoin THEN HaltedRestart ELSE SecondWindow)
    /\ Compatible'
Complete == Trusted /\ (IF HaltedJoin THEN boot.stage = "reopened" ELSE AfterStop!Trusted)
Report ==
    IF Complete /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
==========================================================================
