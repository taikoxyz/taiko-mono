------------------------- MODULE WaitVoteTrace -------------------------
EXTENDS WaitInputs, TLC, TraceData
VARIABLE history

Selected ==
    IF Scenario = "ProposalWait"
    THEN (cfg.outcome = "syncing" /\ cfg.b42 \in {2,3})
         \/ (cfg.outcome = "invalid" /\ cfg.b42 = 2)
    ELSE cfg.b42 = 0
Done ==
    CASE Mode = 3 -> p.mail = "drained"
      [] Mode = 4 -> p.first.value # "none"
      [] OTHER -> Applied = 42

\* With a peer, Queue and Drain track both inputs. With a sole signer
\* the round's only proposal timeout arrives during the first blocked
\* call. If this is FinalizeBlock it remains queued until NewHeight.
PeerQueued == p.mail = "queued"
TimeoutQueued ==
    IF cfg.b42 > 0 THEN PeerQueued
    ELSE (WaitForProposal /\ p.stage \in {"waiting","ready","voted"})
         \/ (~WaitForProposal /\ f.gate = "confirmed")
PrevoteCode ==
    CASE p.first.value = "none" -> 0 [] p.first.value = "X" -> 1 [] p.first.value = "nil" -> 2
\* A peer decision is insufficient. The local block store gets the
\* decision once A learns it, before the app can advance the state store.
Observation ==
    <<Applied+1, p.local, PrevoteCode, IF PeerQueued THEN 1 ELSE 0,
      IF TimeoutQueued THEN 1 ELSE 0, Applied, IF Learned THEN 1 ELSE 0>>
Sample(event) ==
    history' = Append(history, <<Mode,cfg.b42,event>> \o Observation')

Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit ==
    /\ Init /\ Selected /\ history = <<>> /\ Compatible
TraceNext ==
    /\ ~Done /\ Next
    \* In the two-voter wait, inject the inputs before allowing recovery.
    /\ (Mode = 3 /\ p.mail = "empty") => p'.stage # "ready"
    /\ CASE ~PeerQueued /\ PeerQueued' -> Sample(1)
          [] cfg.b42 = 0 /\ p.stage = "checking" /\ p'.stage = "waiting" -> Sample(1)
          [] p'.first # p.first -> Sample(2)
          [] PeerQueued /\ p'.mail = "drained" -> Sample(3)
          [] f.gate # "confirmed" /\ f'.gate = "confirmed" /\ ~f'.ready -> Sample(4)
          [] Applied' = 42 -> Sample(5)
          [] OTHER -> UNCHANGED history
    /\ Compatible'
Report ==
    IF Done /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
=========================================================================
