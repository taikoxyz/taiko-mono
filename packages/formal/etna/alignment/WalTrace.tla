--------------------------- MODULE WalTrace ---------------------------
EXTENDS Etna, TLC, TraceData
VARIABLE history

\* Observe the local validator only. Peers have a quorum on their own.
BlockCode(block) == CASE block = "none" -> 0 [] block = "X" -> 1 [] block = "Y" -> 2
Row(step) ==
    <<IF cfg.wal = "retained" THEN 1 ELSE 2, step,
      BlockCode(w.lock), BlockCode(w.vote), BlockCode(w.precommit)>>
Rows ==
    CASE Saved < 2 /\ Saved' = 2 -> Append(history, Row(1)')
      [] w.lock = "pending" /\ w'.lock # "pending" -> Append(history, Row(2)')
      [] w'.vote # w.vote -> Append(history, Row(3)')
      [] w'.pol # w.pol -> Append(history, Row(4)')
      [] w'.precommit # w.precommit -> Append(history, Row(5)')
      [] OTHER -> history
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit ==
    /\ Init /\ cfg.b44 = 3 /\ history = <<>>
TraceNext ==
    /\ w.precommit = "none" /\ Next
    /\ w'.proposal # "X"
    /\ w'.proposal # "none" => s'.stores = "same"
    /\ history' = Rows /\ Compatible'
Report ==
    IF w.precommit # "none" /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
========================================================================
