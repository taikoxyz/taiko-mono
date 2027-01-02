---------------------------- MODULE SyncTrace ----------------------------
EXTENDS Etna, TLC, TraceData
VARIABLES history, mode

\* The peer has no block above s. Map o..s to the concrete chain 0..10.
\* The mode selects a process interruption, never a verdict.
CutPoint == CASE mode \in {1,6,7} -> "none" [] mode = 2 -> "ready"
              [] mode = 3 -> "block" [] mode = 4 -> "first"
              [] mode = 5 -> "installedState"
Relative(h) == IF h = 0 THEN 0 ELSE h - InitialStart
Installed == CASE boot.store = "installedState" -> 1
               [] boot.store \in {"ready","running","block"} -> 2
               [] OTHER -> 0
Row(step) ==
    \* The new process has not polled yet. The finalized Inbox is external
    \* to the app. A failed record read still leaves a known target.
    LET fresh == boot.stage # "reopened" /\ boot'.stage = "reopened"
        phase == IF Trusted' THEN 2 ELSE IF fresh THEN 0 ELSE 1
    IN <<mode, step, Relative(Applied'), Relative(boot'.published),
         IF boot'.store \in {"installedState","ready"} THEN Relative(boot'.prefix) ELSE 0,
         phase, IF fresh THEN 0 ELSE Relative(c'.final.height),
         IF fresh THEN 0 ELSE c'.final.pin - ParentCut.pin + 1, Installed'>>
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit ==
    /\ Init /\ cfg.join = "tip"
    /\ mode \in (IF HaltedJoin THEN 6..7 ELSE 1..5)
    /\ history = <<>> /\ Compatible

\* Go reads the marker before invoking NewNode. In mode 3 the handshake
\* itself executes the saved block. Sample the tip after the trust refresh.
FirstSession ==
    /\ ~Trusted /\ boot.stage # "reopened" /\ Next
    /\ c'.matched # c.matched => s.phase \in {"checking","full"}
    /\ ~c'.waitedForRecord
    /\ boot'.crash \in {"none",CutPoint}
    /\ IF boot.crash = "none" /\ CutPoint # "none" /\
          (IF mode = 4 THEN boot.stage = "first" ELSE boot.store = CutPoint)
       THEN boot'.crash = CutPoint
       ELSE TRUE
    /\ LET step == CASE boot.stage = "start" -> IF boot.crash = "none" THEN 1 ELSE 5
                     [] mode = 5 /\ boot.crash = "none" /\ boot.store = "staged"
                        /\ boot'.store = "installedState" -> 6
                     [] boot.store # "ready" /\ boot'.store = "ready" -> 2
                     [] boot.stage = "replay" /\ boot'.stage = "first" -> 3
                     [] Trusted' -> 4
                     [] OTHER -> 0
       IN history' = IF step = 0 THEN history ELSE Append(history, Row(step))

\* Only the schedule with a missing RPC reply observes a stutter. The
\* successful retry must use the protocol's ReadRecord at the new pin.
SecondSession ==
    /\ HaltedJoin
    /\ \/ Next /\ ReopenTip /\ history' = Append(history, Row(5))
       \/ /\ boot.stage = "reopened" /\ ~Trusted
          /\ IF mode = 7 /\ history[Len(history)][2] = 5
             THEN UNCHANGED vars /\ history' = Append(history, Row(7))
             ELSE Next /\ ReadRecord /\ ~c'.waitedForRecord /\ history' = Append(history, Row(8))
TraceNext ==
    /\ FirstSession \/ SecondSession
    /\ UNCHANGED mode /\ Compatible'
Report ==
    IF Trusted /\ boot.crash = CutPoint /\ (~HaltedJoin \/ boot.stage = "reopened")
       /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
=========================================================================
