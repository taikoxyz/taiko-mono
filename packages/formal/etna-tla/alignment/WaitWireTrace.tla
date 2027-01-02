------------------------- MODULE WaitWireTrace -------------------------
EXTENDS WaitInputs, TLC, TraceData
VARIABLES history, boundary, comet

\* The shared model combines the proposal verdict and its prevote. A
\* response is visible to the caller before FilePV signs. With one
\* signer, learning the decision entails a matching precommit.
Signature ==
    IF Learned THEN 3
    ELSE IF p.first.value = "none" \/ boundary = "verdict" THEN 0
    ELSE IF p.first.value = "X" THEN 1 ELSE 2
AppAnchor ==
    IF Applied = 41 THEN 100
    ELSE IF NeedsWitness(f.blocks[1]) THEN Target.number ELSE 100
Observation(event) ==
    LET slot == IF event \in {1,4} THEN 2
                ELSE IF boundary \in {"pending","recorded"} THEN 1 ELSE 0
        stored == IF boundary \in {"recorded","published","complete"} THEN 1 ELSE 0
    IN <<Applied,slot,AppAnchor,Signature,IF Learned THEN 1 ELSE 0,stored,comet>>
Sample(event,result) ==
    history' = Append(history, <<Mode,event,result>> \o Observation(event)')
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit ==
    /\ Init /\ cfg.b42 = 0
    /\ history = <<>> /\ boundary = "open" /\ comet = Applied /\ Compatible
OpenStep ==
    /\ Next /\ UNCHANGED comet
    /\ CASE p.stage = "checking" /\ p'.stage = "waiting" ->
                /\ UNCHANGED boundary /\ Sample(1,0)
          [] p'.first # p.first ->
                /\ boundary' = "verdict" /\ Sample(2,IF p'.first.value = "X" THEN 1 ELSE 2)
          [] f.gate # "confirmed" /\ f'.gate = "confirmed" /\ ~f'.ready ->
                /\ UNCHANGED boundary /\ Sample(4,0)
          [] OTHER -> UNCHANGED <<history,boundary>>

\* Split the successful Apply at the observable caller boundaries.
\* Only the application's Commit advances the abstract app height.
\* No other abstract transition can interleave within this call.
Done == boundary \in {"complete","nil"}
TraceNext ==
    /\ ~Done
    /\ CASE boundary = "verdict" ->
                /\ UNCHANGED <<vars,comet>>
                /\ boundary' = IF p.first.value = "nil" THEN "nil" ELSE "open"
                /\ Sample(3,0)
          [] boundary = "pending" ->
                /\ UNCHANGED <<vars,comet>> /\ boundary' = "recorded" /\ Sample(6,0)
          [] boundary = "recorded" ->
                /\ Next /\ Apply /\ UNCHANGED comet /\ boundary' = "published" /\ Sample(7,1)
          [] boundary = "published" ->
                /\ UNCHANGED vars /\ comet' = Applied /\ boundary' = "complete" /\ Sample(8,0)
          [] boundary = "open" ->
                IF ENABLED (Next /\ Apply)
                THEN /\ UNCHANGED <<vars,comet>> /\ boundary' = "pending" /\ Sample(5,1)
                ELSE OpenStep
    /\ Compatible'
Report ==
    IF Done /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
=========================================================================
