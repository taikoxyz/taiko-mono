------------------------- MODULE ProofServiceTrace --------------------------
EXTENDS PressureSteps
VARIABLES transient, early, phase, requests, ceiling, same, observed

\* Only the worker's first response and the timing of the competing
\* landing are inputs. A request is observed after native validation.
ServiceInit ==
    /\ WindowInit([ProofWindow EXCEPT !.landTo = 43]) /\ Mode = 12
    /\ transient \in 0..1 /\ early \in 0..1
    /\ Exporting => transient = early
    /\ phase = "starting" /\ requests = 0 /\ ceiling = 2 /\ same = 0
    /\ observed = <<>>

Sample(event, lo, hi) ==
    observed' = Append(observed,
        <<transient, early, event, lo, hi, requests', IF event = 2 THEN same' ELSE 0,
          Frontier'-40, c'.final.height-40, Applied'-40, Committed'.height-40,
          IF Within(Applied'+1, Committed') THEN 0 ELSE 1>>)

\* Follow real tip decisions and anchor adoption in the shared model.
\* An included rival only releases capacity after L1 finality and adoption.
ProgressClient ==
    /\ phase \in {"starting", "included"}
    /\ PressureStep /\ Frontier' = Frontier
    /\ UNCHANGED requests
    /\ IF Applied' > Applied
       THEN /\ phase' = CASE Applied' = 43 -> phase
                             [] Applied' = 44 /\ early = 0 -> "stopped"
                             [] OTHER -> "submit"
            /\ UNCHANGED ceiling
            /\ same' = 0
            /\ Sample(IF Applied' = 42 THEN 1 ELSE Applied'-36, 0, 0)
       ELSE UNCHANGED <<phase, ceiling, same, observed>>

\* A terminal Capacity error ends Runner.run. Only the harness starts a
\* fresh Runner. The host stays up and the competing lander is independent.
RestartLander ==
    /\ phase = "stopped"
    /\ phase' = "submit" /\ ceiling' = 2
    /\ UNCHANGED <<vars, history, same, requests>>
    /\ Sample(9, 0, 0)

\* The early rival path keeps the runner. Its next step reconciles the
\* old cap with the latest L1 snapshot, independently of anchor adoption.
Request ==
    /\ phase = "submit" /\ ceiling > 0
    /\ ceiling' = IF Frontier > 40 THEN 2 ELSE ceiling
    /\ requests' = requests + 1 /\ phase' = "pending"
    /\ UNCHANGED <<vars, history, same>>
    /\ Sample(2, Frontier-40, Frontier-40+ceiling')

Refusal ==
    /\ phase = "pending"
    /\ UNCHANGED <<vars, history, requests>>
    /\ IF requests = 1 /\ transient = 1
       THEN /\ phase' = "submit" /\ same' = 1 /\ UNCHANGED ceiling
            /\ Sample(3, Frontier-40, Frontier-40+ceiling)
       ELSE /\ ceiling' = ceiling \div 2 /\ same' = 0
            /\ phase' = CASE Frontier = 42 -> "done"
                          [] early = 1 -> "rival"
                          [] OTHER -> "submit"
            /\ Sample(4, Frontier-40, Frontier-40+ceiling)

\* Refusing a one-block job prevents another request at the same checkpoint.
Exhausted ==
    /\ phase = "submit" /\ ceiling = 0
    /\ phase' = "rival"
    /\ UNCHANGED <<vars, history, requests, same, ceiling>>
    /\ Sample(5, 0, 0)

Rival ==
    /\ phase = "rival"
    /\ PressureStep /\ Frontier' = Applied
    /\ phase' = "included"
    /\ UNCHANGED <<requests, same, ceiling>>
    /\ Sample(6, Frontier-40, Applied-40)

ServiceNext ==
    /\ UNCHANGED <<early, transient>>
    /\ ProgressClient \/ Request \/ Refusal \/ Exhausted \/ Rival \/ RestartLander
    /\ Exporting \/ \E log \in Logs :
         Len(observed') <= Len(log) /\ observed' = SubSeq(log,1,Len(observed'))

\* Check the response against its actual predecessor. A temporary failure
\* preserves the same job. A capacity refusal narrows only that checkpoint.
CapacityOrder ==
    /\ SwitchOrigin
    /\ requests <= 4
    /\ ceiling \in 0..2
    /\ phase = "rival" => ceiling = early
    /\ phase = "stopped" => early = 0 /\ Applied = 44 /\ ceiling = 0
    /\ phase = "submit" /\ Applied = 44 => ceiling = (IF early = 0 THEN 2 ELSE 1)
    /\ phase = "pending" => ceiling > 0
    /\ Frontier > 40 => phase \in {"included","stopped","submit","pending","done"}
    /\ phase = "done" => Applied = 44 /\ requests = 3 + transient - early
    /\ \A i \in DOMAIN observed :
         LET row == observed[i]
             prev == observed[IF i = 1 THEN 1 ELSE i-1]
             event == row[3]
         IN /\ row[11] <= row[9] /\ row[9] <= row[8]
            /\ row[10] = (IF event = 7 THEN 3 ELSE row[11]+2)
            /\ row[12] = (IF event = 7 THEN 0 ELSE 1)
            /\ event # 2 => row[6] = prev[6] /\ row[7] = 0
            /\ event = 2 =>
                 /\ row[4] = row[8] /\ row[4] < row[5] /\ row[5] <= row[10]
                 /\ row[6] = prev[6]+1
                 /\ CASE prev[3] = 3 -> row[7] = 1 /\ SubSeq(row,4,5) = SubSeq(prev,4,5)
                       [] prev[3] = 4 -> row[7] = 0 /\ row[5] = 1 /\ prev[5] = 2
                       [] OTHER -> /\ prev[3] = (IF row[8] = 0 THEN 1 ELSE 9-early)
                                   /\ row[7] = 0 /\ row[5] = row[10]
            /\ event \in {3,4} => prev[3] = 2 /\ SubSeq(prev,4,6) = SubSeq(row,4,6)
            /\ event \in {3,4} => (event = 3) = (transient = 1 /\ row[6] = 1)
            /\ event = 5 => prev[3] = 4 /\ prev[5] = 1 /\ row[6] = prev[6]
            /\ event = 6 =>
                 /\ row[8] = 2 /\ row[9] = 0 /\ row[10] = 2
                 /\ prev[3] = (IF early = 1 THEN 4 ELSE 5)
            /\ event \in {7,8} => prev[3] = event-1 /\ row[9] = 2 /\ row[11] = 2
            /\ event = 9 => early = 0 /\ prev[3] = 8 /\ row[10] = 4

Report ==
    IF phase = "done" /\ (Exporting \/ observed \in Logs)
    THEN PrintT("ETNA " \o ToString(observed))
    ELSE TRUE
=============================================================================
