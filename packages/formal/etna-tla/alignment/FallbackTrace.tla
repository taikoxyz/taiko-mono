------------------------ MODULE FallbackTrace ------------------------
EXTENDS Etna, TLC, TraceData
VARIABLE history

\* A lagging L1 catches up before cold finalization. Only the main
\* scenario varies peer voting power and the timing of finality.
Mode == CASE cfg.handover = "local" -> 21
          [] cfg.handover = "peer" -> 22
          [] cfg.handover = "cold" -> 23
          [] cfg.handover = "stored" -> 24
          [] cfg.keyRestart = "cache" -> 18
          [] cfg.keyRestart = "disk" -> 19
          [] cfg.keyRestart = "pending" -> 20
          [] OTHER -> 14 + (IF cfg.l1 = "lag" THEN 1 ELSE 0)
                         + (IF cfg.exercise = "candidate" THEN 2 ELSE 0)
Sample(step,status) ==
    LET pending == CASE f.finalized45 /\ Applied = 44 -> 45
                     [] SelectionReady /\ Applied = 41 -> 42
                     [] f.write44 = "pending" -> 44 [] OTHER -> 0
        head == CASE f.write44 = "replay" -> 44
                  [] pending # 0 -> pending
                  [] Applied = 41 /\ f.selection # "idle" -> 42 [] OTHER -> ExecutionHead
        \* The new fixture rotates to distinct members at 46. A restart
        \* before Commit loses the pending choice until the replay.
        source == CASE f.keys45 = "fallback" -> 1
                    [] Handover /\ (f.write44 = "pending" \/ Applied = 44) -> 3
                    [] f.selection = "candidate" -> 2
                    [] f.selection = "fallback" -> 1 [] OTHER -> 0
        held == IF p.prefetched \/ f.selection = "fallback" \/ f.build44 \in {"ready","stored"}
                   \/ f.keys45 \in {"cached","fallback"} THEN 1 ELSE 0
        pin == IF step \in {24,25} THEN c.final.pin ELSE 0
    IN <<Mode,step,status,Applied,head,pending,source,held,pin>>
TrustSample(step) == Sample(step, IF Trusted THEN 1 ELSE 0)
ExecutionSample(step) == Sample(step, IF Trusted THEN 44 ELSE 0)
Rows ==
    CASE p.stage = "checking" /\ p'.stage = "waiting" -> Append(history, Sample(15,0)')
      [] p.first.value # p'.first.value ->
            Append(history, Sample(16, IF p.first.value = "X" THEN 1 ELSE 2)')
      [] f.selection = "idle" /\ f'.selection = "waiting" -> Append(history, Sample(17,0)')
      [] ~SelectionReady /\ SelectionReady' -> Append(history, Sample(18,0)')
      [] Applied = 41 /\ Applied' = 42 -> Append(history, Sample(19,0)')
      [] Applied = 42 /\ Applied' = 43 -> Append(history, Sample(20,0)')
      [] s.stores # s'.stores -> Append(history, TrustSample(23)')
      [] c.matched # c'.matched -> Append(history, TrustSample(25)')
      [] Applied = 43 /\ Applied' = 44 -> Append(history, Sample(27,0)')
      [] Applied = 44 /\ Applied' = 45 -> Append(history, Sample(36,0)')
      [] f.keys45 # f'.keys45 ->
          (CASE f'.keys45 = "empty" -> Append(history, Sample(30,2)')
             [] f'.keys45 = "judging" -> Append(history, Sample(32,0)')
             [] f'.keys45 = "cached" ->
                   Append(history, Sample(IF cfg.handover = "local" THEN 31 ELSE 33,1)')
             [] f'.keys45 = "waiting" -> Append(history, Sample(34,0)')
             [] f'.keys45 = "available" -> history
             [] f'.keys45 = "fallback" -> Append(history, Sample(35,0)'))
      [] f.write44 = "replay" /\ f'.write44 = "pending" -> Append(history, ExecutionSample(29)')
      [] f'.write44 = "pending" /\ f.write44 = "idle" -> Append(history, ExecutionSample(26)')
      [] f.build44 # f'.build44 -> Append(history,
            IF f'.build44 = "empty" THEN Sample(21,2)' ELSE Sample(22,1)')
      [] OTHER -> history

Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit == Init /\ cfg.b42 = 3 /\ history = <<>>
LastStep == IF history = <<>> THEN 0 ELSE history[Len(history)][2]
Complete == CASE Handover -> LastStep = 36
              [] Mode \in {19,20} -> LastStep = 28
              [] Mode = 18 -> Applied = 44
              [] Mode = 17 -> f.build44 = "ready"
              [] OTHER -> Applied = 42
\* A failed record lookup stutters immediately before each successful
\* poll. In mode 20 the pair can run on either side of either ABCI call.
\* Modes 21..24 start their height-45 comparison with trust restored after Commit.
TraceNext ==
    /\ ~Complete
    /\ \/ /\ ~Matched /\ LastStep # 24
          /\ ~Handover \/ Applied = 44
          /\ UNCHANGED vars /\ history' = Append(history, TrustSample(24))
       \/ /\ Mode \in {19,20} /\ Applied = 44 /\ s.stores = "same" /\ Trusted
          /\ UNCHANGED vars
          /\ history' = Append(history, Sample(28, IF f.build44 = "stored" THEN 1 ELSE 2))
       \/ /\ Next /\ Decided' <= Applied + 1 /\ ~c'.waitedForRecord
          /\ f'.gate # "waiting" /\ view'.at101 = "h101"
          /\ (LastStep = 24) <=> (~Matched /\ Matched')
          /\ Mode = 18 /\ s.stores = "running" => Saved' = 0
          /\ cfg.keyRestart = "pending" /\ s.stores = "running" => Applied' < 44
          /\ history' = Rows
    /\ Compatible'
Report ==
    IF Complete /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
=======================================================================
