--------------------------- MODULE WalTrace ---------------------------
EXTENDS Etna, TLC, TraceData
VARIABLES history, retry

\* Observe the local validator only. Peers have a quorum on their own.
\* While the log is being read, no lock has yet been restored.
BlockCode(block) ==
    CASE block \in {"none","pending"} -> 0 [] block = "X" -> 1 [] block = "Y" -> 2
Sample(step,request,queued) ==
    LET kind == CASE request = "none" -> 0 [] request = "prevote" -> 1 [] request = "same" -> 2
        reply == IF kind = 0 THEN 0 ELSE IF FileReply(request) = "saved" THEN 1 ELSE 2
    IN <<IF cfg.wal = "retained" THEN 1 ELSE 2, step,
         BlockCode(w.lock), BlockCode(w.vote), BlockCode(w.precommit), kind, reply, queued>>
Row(step) == Sample(step,"none",0)
Rows ==
    CASE Saved < 2 /\ Saved' = 2 -> Append(history, Row(1)')
      [] w.lock = "pending" /\ w'.lock = "none" -> Append(history, Row(4)')
      [] w'.vote # w.vote -> Append(history, Row(5)')
      [] w'.pol # w.pol -> Append(history, Row(6)')
      [] w'.precommit # w.precommit -> Append(history, Row(7)')
      [] OTHER -> history

\* The retained suffix contains the proposal and the peer prevote quorum.
\* Replaying the proposal asks for a prevote while the lock is still empty.
\* ReplayWal restores X on the quorum, then FilePV sees the precommit.
\* Only after SignVote returns can consensus enqueue the saved response.
ReplayInput == w.lock = "pending" /\ CanSign(44) /\ cfg.wal = "retained"
EarlierStep ==
    /\ UNCHANGED vars /\ retry' = "prevote"
    /\ history' = Append(history, Sample(2,retry',0))
RestoreLock ==
    /\ Next /\ w'.lock = "X" /\ retry' = "same"
    /\ history' = Append(history, Sample(3,retry,0)')
Collect ==
    /\ UNCHANGED vars /\ retry' = "none"
    /\ LET queued == IF FileReply(retry) = "saved" THEN BlockCode(w.lock) ELSE 0
       IN history' = Append(history, Sample(4,"none",queued))

Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit ==
    /\ Init /\ cfg.b44 = 3 /\ history = <<>> /\ retry = "none"
TraceNext ==
    /\ w.precommit = "none"
    /\ IF retry = "same" THEN Collect
       ELSE IF ReplayInput THEN IF retry = "none" THEN EarlierStep ELSE RestoreLock
       ELSE /\ Next /\ UNCHANGED retry /\ history' = Rows
    /\ w'.proposal # "X"
    /\ w'.proposal # "none" => s'.stores = "same"
    /\ Compatible'

\* Check request, result and queue separately from the round-one votes.
RequestOrder ==
    LET kept == cfg.wal = "retained"
        steps == IF kept THEN <<1,2,3,4,5,6,7>> ELSE <<1,4,5,6,7>>
    IN /\ Len(history) <= Len(steps)
       /\ (w.precommit # "none") <=> Len(history) = Len(steps)
       /\ retry # "none" => Saved = 2 /\ CanSign(44) /\ kept
       /\ \A i \in DOMAIN history :
           LET r == history[i]
               step == steps[i]
           IN /\ r[2] = step
              /\ step = 2 => r[3] = 0
              /\ step = 3 => r[3] = 1
              /\ step = 4 => r[3] = IF kept THEN 1 ELSE 0
              /\ <<r[6],r[7],r[8]>> =
                    CASE step = 2 -> <<1,2,0>>
                      [] step = 3 -> <<2,1,0>>
                      [] step = 4 /\ kept -> <<0,0,1>>
                      [] OTHER -> <<0,0,0>>
Report ==
    IF w.precommit # "none" /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
========================================================================
