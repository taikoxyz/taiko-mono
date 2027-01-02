-------------------------- MODULE SuccessorSteps --------------------------
EXTENDS LateInputs
VARIABLES delivery, arrived, extraVote, embedded

\* In these schedules B delivers its own block vote. A delivers its own
\* block vote before B's precommit reaches it, but never its own nil.
\* Comet flags are absent (1), commit (2) and nil (3).
SeenA == IF "A" \in p.second THEN 2 ELSE 1
SeenB == IF Quorum(42, {"B"}) THEN 1 ELSE 2
OutgoingA == IF "A" \in p.second THEN 2 ELSE 3

\* B can add A's delayed vote to its live LastCommit only in NewHeight.
\* The saved seen commit stays at its earlier value. The proposal freezes
\* the live commit before B prevotes. Afterwards the vote has no effect.
LiveB ==
    IF Decided = 43 THEN 0
    ELSE IF extraVote THEN OutgoingA ELSE SeenB
\* Only A has a seat (seat 0) in the post-state of Y. No bitmap is
\* observable until B processes its proposal.
MissBit == IF embedded = 0 THEN 2 ELSE IF embedded = 2 THEN 0 ELSE 1

SuccessorStart ==
    /\ LateStart
    /\ delivery \in (IF Quorum(42, {"B"}) THEN 0..2 ELSE {0})
    /\ arrived = FALSE /\ extraVote = FALSE /\ embedded = 0
SuccessorVars == <<vars, route, delivery, arrived, extraVote, embedded>>

Prefix(RecordEvent(_)) ==
    /\ Next /\ Schedule /\ UNCHANGED <<arrived, extraVote, embedded>>
    /\ RecordEvent(IF Applied' = 42 THEN 1 ELSE 0)
ReceiveOldVote(RecordEvent(_)) ==
    /\ UNCHANGED <<vars, embedded>>
    /\ arrived' = TRUE /\ extraVote' = (f.votes[43] = {}) /\ RecordEvent(2)
SignOrApply(RecordEvent(_)) ==
    /\ Next /\ UNCHANGED <<arrived, extraVote>>
    /\ IF embedded = 0
       THEN Prevote("B") /\ embedded' = LiveB /\ RecordEvent(3)
       ELSE /\ UNCHANGED embedded
            /\ IF "B" \notin f.precommits[43] /\ Quorum(43, f.votes[43])
               THEN Precommit("B") /\ RecordEvent(5)
               ELSE IF "A" \notin f.votes[43] THEN Prevote("A") /\ RecordEvent(4)
               ELSE IF "A" \notin f.precommits[43] THEN Precommit("A") /\ RecordEvent(6)
               ELSE IF Decided = 42 THEN DecideLater /\ RecordEvent(7)
               ELSE Apply /\ RecordEvent(8)
SuccessorStep(RecordEvent(_)) ==
    /\ Applied < 43 /\ UNCHANGED <<route, delivery>>
    /\ IF Applied = 41 THEN Prefix(RecordEvent)
       ELSE IF ~arrived /\ ((delivery = 1 /\ embedded = 0) \/ (delivery = 2 /\ embedded # 0))
            THEN ReceiveOldVote(RecordEvent) ELSE SignOrApply(RecordEvent)
===========================================================================
