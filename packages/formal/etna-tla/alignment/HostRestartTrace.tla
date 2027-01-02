------------------------ MODULE HostRestartTrace ------------------------
EXTENDS PressureSteps, LanderStep
VARIABLES cold, covered, phase, ticket, held, task, calls, posts, replies, sent, rival, observed
hostVars == <<vars,history,cold,covered,phase,ticket,held,task,calls,posts,replies,sent,rival,observed>>

\* A provider deadline expires while a native result is in transit.
\* The runner retains its batch. Only the host can lose its memory.
HostInit ==
    /\ WindowInit(ProofWindow)
    /\ cold \in 0..1 /\ covered \in 0..1 /\ phase = "fill"
    /\ ticket = "none" /\ held = 0 /\ task = FALSE
    /\ calls = 0 /\ posts = 0 /\ replies = 0 /\ sent = 0 /\ rival = 0
    /\ observed = <<>>

\* A fresh batch after the intervening L1 block would use another pin.
Original == [packet |-> Packet(40,42), pin |-> 0]
RetryJob == IF held = 1 THEN ticket ELSE [Original EXCEPT !.pin = 1]
Sample(event, outcome) ==
    LET same == event \in {6,7} /\ calls' = 2 /\ ticket' = Original
    IN observed' = Append(observed,
        <<cold, covered, event, calls', posts', replies', sent', rival', outcome,
          IF same THEN 1 ELSE 0, Frontier'-40, c'.final.height-40, Applied'-40,
          Committed'.height-40, IF Within(Applied'+1, Committed') THEN 0 ELSE 1,
          IF event \in {2,3,4,6} /\ task' THEN 1 ELSE 0>>)

\* The inherited anchor blocks height 3. Only finality and adoption
\* allow a successor, even if a rival already covered the job.
Advance ==
    /\ phase \in {"fill","adopt"} /\ PressureStep /\ Frontier' = Frontier
    /\ UNCHANGED <<ticket,held,task,calls,posts,replies,sent,rival>>
    /\ IF phase = "fill" /\ Applied' = 42
       THEN /\ phase' = "start" /\ Sample(1,0)
       ELSE IF phase = "adopt" /\ Applied' = 44
            THEN /\ phase' = "done" /\ Sample(8,0)
            ELSE UNCHANGED <<phase,observed>>

FirstRequest ==
    /\ phase = "start" /\ phase' = "pending"
    /\ ticket' = Original /\ task' = TRUE
    /\ calls' = 1 /\ posts' = 1
    /\ UNCHANGED <<vars,history,held,replies,sent,rival>>
    /\ Sample(2,0)

\* The caller stops polling. No provider reply reached the caller.
Deadline ==
    /\ phase = "pending" /\ phase' = "expired"
    /\ held' = Retained(TRUE,1,FALSE)
    /\ UNCHANGED <<vars,history,ticket,task,calls,posts,replies,sent,rival>>
    /\ Sample(3,3)

RestartHost ==
    /\ phase = "expired"
    /\ task' = IF cold = 1 THEN FALSE ELSE task
    /\ phase' = IF covered = 1 THEN "compete" ELSE "check"
    /\ UNCHANGED <<vars,history,ticket,held,calls,posts,replies,sent,rival>>
    /\ Sample(4,0)

Publish ==
    /\ VerdictAtL1(ticket.packet, Packet(Frontier,Applied), TRUE) = "ok"
    /\ PressureStep /\ Frontier' = ticket.packet.tip.height

RivalPublishes ==
    /\ phase = "compete" /\ Publish
    /\ phase' = "check" /\ rival' = rival+1
    /\ UNCHANGED <<ticket,held,task,calls,posts,replies,sent>>
    /\ Sample(5,0)

\* The next poll compares the latest included checkpoint before
\* contacting the provider. Only a new host needs a second worker POST.
Active == Frontier < ticket.packet.tip.height
PostAgain ==
    /\ phase = "check" /\ Active /\ ~task
    /\ phase' = "submitted" /\ ticket' = RetryJob /\ task' = TRUE
    /\ calls' = calls+1 /\ posts' = posts+1
    /\ UNCHANGED <<vars,history,held,replies,sent,rival>>
    /\ Sample(6,0)

Finish ==
    /\ phase \in {"check","submitted"} /\ phase' = "adopt"
    /\ UNCHANGED <<task,posts,rival>> /\ held' = 0
    /\ IF Active
       THEN /\ task /\ Publish
            /\ ticket' = RetryJob
            /\ calls' = IF phase = "check" THEN calls+1 ELSE calls
            /\ replies' = replies+1 /\ sent' = sent+1
            /\ Sample(7,1)
       ELSE /\ UNCHANGED <<vars,history,ticket,calls,replies,sent>>
            /\ Sample(7,2)

HostNext ==
    /\ UNCHANGED <<cold,covered>>
    /\ Advance \/ FirstRequest \/ Deadline \/ RestartHost \/ RivalPublishes \/ PostAgain \/ Finish
    /\ Exporting \/ \E log \in Logs :
         Len(observed') <= Len(log) /\ observed' = SubSeq(log,1,Len(observed'))

HostOrder ==
    /\ SwitchOrigin
    /\ replies = sent /\ sent+rival <= 1 /\ posts <= calls /\ calls <= 2
    /\ Frontier = 40 + 2*(sent+rival)
    /\ calls > 0 => ticket = Original
    /\ phase \in {"expired","compete","check","submitted"} => held = 1
    /\ phase \in {"compete","check"} => task = (cold = 0)
    /\ phase \in {"adopt","done"} =>
         /\ calls = 2-covered /\ posts = 1+cold*(1-covered)
         /\ rival = covered /\ sent = 1-covered /\ held = 0
    /\ phase = "done" => Applied = 44 /\ Committed.height = 42 /\ c.final.height = 42
    /\ \A i \in DOMAIN observed :
         LET row == observed[i]
             event == row[3]
             prior == IF i = 1 THEN 0 ELSE observed[i-1][3]
         IN /\ prior = CASE event = 6 -> 4
                         [] event = 7 -> IF covered = 1 THEN 5 ELSE IF cold = 1 THEN 6 ELSE 4
                         [] OTHER -> event-1
            /\ row[9] = (CASE event = 3 -> 3 [] event = 7 -> 1+covered [] OTHER -> 0)
            /\ row[10] = (IF event \in {6,7} /\ covered = 0 THEN 1 ELSE 0)
            /\ row[15] = 1
            /\ row[16] = (CASE event \in {2,3,6} -> 1 [] event = 4 -> 1-cold [] OTHER -> 0)
            /\ event \in 2..4 => SubSeq(row,4,8) = <<1,1,0,0,0>>
            /\ event = 5 => covered = 1 /\ SubSeq(row,4,8) = <<1,1,0,0,1>>
            /\ event = 6 => covered = 0 /\ cold = 1 /\ SubSeq(row,4,8) = <<2,2,0,0,0>>
            /\ event < 8 => SubSeq(row,12,14) = <<0,2,0>>
            /\ row[11] = (IF event \in {5,7,8} THEN 2 ELSE 0)

HostSpec == HostInit /\ [][HostNext]_hostVars /\ WF_hostVars(HostNext)
HostProgress == (Exporting /\ phase = "expired") ~> (phase = "done")
Report ==
    IF phase = "done" /\ (Exporting \/ observed \in Logs)
    THEN PrintT("ETNA " \o ToString(observed))
    ELSE TRUE
=============================================================================
