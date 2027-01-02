------------------------- MODULE RolloutTrace --------------------------
EXTENDS UpgradeSchedule, Sequences, TLC, TraceData
VARIABLES kind, cancel, late, node, history

\* START-10.1-2, 3e..3f, 14a..14d. Both builds implement ruleset 0.
\* The first L1 anchor contains either a pending ruleset 1 (1) or a
\* planned stop (2). Codes 3 and 4 identify their respective cancellations.
\* An operator may replace the client before crossing the threshold or
\* after observing the old build there. Both choices retain the same home.
Threshold == Age + 600
Deferred == Threshold + 100
Pending == Write(Empty, IF kind = 1 THEN Rules(0,1,Threshold) ELSE Stop(0,Threshold))
AfterL1 ==
    IF cancel = 0 THEN Pending
    ELSE Write(Pending, IF kind = 1 THEN Rules(12,1,Deferred) ELSE Stop(12,0))
Tag(s) ==
    CASE s = [Empty EXCEPT !.following = 1, !.at = Threshold] -> 1
      [] s = [Empty EXCEPT !.stop = Threshold] -> 2
      [] s = [Empty EXCEPT !.following = 1, !.at = Deferred] -> 3
      [] s = Empty -> 4
      [] OTHER -> 0
Bit(b) == IF b THEN 1 ELSE 0
Last == 3 + late
Running == node.phase = "running"
Done == Len(history) = Last
Emit(i, build, delta, pause) ==
    history' = Append(history, <<kind,cancel,late,i,build,Tag(node'.l1),Tag(node'.disk),
                 Bit(node'.reached),delta,pause,Bit(build # 0),
                 Bit(node'.kept),Bit(node'.fatal)>>)

TraceInit ==
    /\ kind \in {1,2} /\ cancel \in 0..1 /\ late \in 0..1
    /\ Exporting => late = (IF kind = 1 THEN cancel ELSE 1 - cancel)
    /\ history = <<>>
    /\ node = [phase |-> "prefix", l1 |-> Pending, disk |-> Pending, build |-> 1,
               reached |-> FALSE, advance |-> 0, kept |-> TRUE, fatal |-> FALSE]

\* Observe two or more commits below the threshold. Then stop the process,
\* optionally cancel while the full lead time remains and finalize a new
\* L1 header beyond the original threshold. No automatic app write occurs.
Prefix ==
    /\ node.phase = "prefix"
    /\ node' = [node EXCEPT !.phase = "down"]
    /\ Emit(1,1,2,0)
FinalizeL1 ==
    /\ node.phase = "down"
    /\ node' = [node EXCEPT !.l1 = AfterL1,
                             !.phase = "offline"]
    /\ Emit(2,0,0,0)

Resume ==
    /\ node.phase = "offline" /\ ~Done
    /\ node' = [node EXCEPT !.build = IF late = 1 /\ Len(history) = 2 THEN 1 ELSE 2,
                             !.advance = 0, !.phase = "running"]
    /\ UNCHANGED history

\* The new finalized header forces the first candidate across the threshold.
\* An unknown ruleset compares the candidate. A stop compares its parent.
\* A second commit confirms continued operation, with further heights folded.
\* Only the order of the timestamps relative to the threshold matters.
\* Reuse the same schedule and decision as UpgradeTrace. The two fixed
\* times represent a parent below or above the boundary across reopens.
Pause ==
    LET p == IF node.reached THEN Threshold + 1 ELSE Threshold - 1
        result == Decision(node.l1, 0, p, Threshold + 2)
    IN IF result = 1 THEN 0 ELSE result
Commit ==
    /\ Running /\ node.advance < 2 /\ Pause = 0
    /\ node' = [node EXCEPT !.advance = @ + 1, !.reached = TRUE, !.disk = node.l1]
    /\ UNCHANGED history
Sample ==
    /\ Running /\ (Pause # 0 \/ node.advance = 2)
    /\ node' = [node EXCEPT !.phase = "offline"]
    /\ Emit(Len(history)+1,node.build,node.advance,Pause)
TraceNext ==
    /\ UNCHANGED <<kind,cancel,late>>
    /\ Prefix \/ FinalizeL1 \/ Resume \/ Commit \/ Sample
    /\ Exporting \/ \E log \in Logs :
        Len(history') <= Len(log) /\ history' = SubSeq(log,1,Len(history'))

Preserved ==
    /\ node.kept /\ ~node.fatal
    /\ Len(history) <= Last
    /\ ~node.reached => Tag(node.disk) = kind
    /\ node.reached => node.disk = node.l1
    /\ Len(history) >= 2 => Tag(node.l1) = kind + 2 * cancel
    /\ \A i \in 3..Len(history) :
          LET r == history[i]
          IN /\ r[5] = (IF i = Last THEN 2 ELSE 1)
             /\ IF cancel = 1 THEN r[8] = 1 /\ r[9] = 2 /\ r[10] = 0
                ELSE IF kind = 1 THEN r[8] = 0 /\ r[9] = 0 /\ r[10] = 2
                ELSE r[8] = 1 /\ r[9] = (IF i = 3 THEN 1 ELSE 0) /\ r[10] = 3
    /\ Exporting /\ ~Done => ENABLED TraceNext
Report ==
    IF Done /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history)) ELSE TRUE
========================================================================
