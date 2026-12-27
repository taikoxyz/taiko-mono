-------------------------- MODULE DrainTrace --------------------------
EXTENDS WaitInputs, TLC, TraceData
VARIABLES history, handled

\* Keep the stock input queues separate until the shared Drain. The
\* proposal timeout is stale. It changes neither vote set.
Senders(actions, a, b) ==
    (IF a \in actions THEN {"A"} ELSE {}) \cup (IF b \in actions THEN {"B"} ELSE {})
Mask(voters) == (IF "A" \in voters THEN 1 ELSE 0) + (IF "B" \in voters THEN 2 ELSE 0)
Prevoters == Senders(handled,2,3)
Committers == Senders(handled,5,6)
NilVotes == {v \in Prevoters : (IF v = "A" THEN p.first.value ELSE p.peer) = "nil"}
\* A prevotes X. B prevotes nil. A signs nil immediately on a nil
\* quorum or on expiry of the split prevote wait.
SignedNil == Quorum(42,NilVotes) \/ 4 \in handled
WaitingForVotes == Quorum(42,Prevoters) /\ ~SignedNil
StockStep ==
    IF p.local = 1 THEN 3
    ELSE IF SignedNil THEN 6 ELSE IF WaitingForVotes THEN 5 ELSE 4
Observation ==
    <<p.local,StockStep,Mask(Prevoters),IF SignedNil THEN 1 ELSE 0,Mask(Committers),
      IF p.round = 1 /\ p.local = 0 THEN 1 ELSE 0, IF p.locked THEN 1 ELSE 0,Applied>>
Sample(action) == history' = Append(history, <<cfg.b42,action>> \o Observation')
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))

TraceInit ==
    /\ Init /\ cfg.b42 \in {2,3} /\ Mode = 3
    /\ handled = {} /\ history = <<>> /\ Compatible
SignBeforeDrain ==
    /\ Next /\ UNCHANGED handled
    /\ IF p.stage = "checking" THEN Inspect
       ELSE IF p.peer = "none" THEN PeerVote
       ELSE IF p.mail = "empty" THEN Queue
       ELSE IF p.stage = "waiting" THEN Restore ELSE Return
    /\ IF p'.stage = "voted" THEN Sample(0) ELSE UNCHANGED history

HandleInput(action) ==
    /\ handled' = handled \cup {action}
    /\ CASE action \in {1,2,3} ->
                IF p.mail = "queued" /\ {1,3} \subseteq handled'
                THEN Next /\ Drain ELSE UNCHANGED vars
          [] action = 4 -> UNCHANGED vars
          [] action \in {5,6} ->
                \* FinishZero abstracts the matching nil precommits.
                IF p.round = 0 /\ Quorum(42,Committers')
                THEN Next /\ FinishZero ELSE UNCHANGED vars
          [] action = 7 -> Next /\ Join
    /\ Sample(action)
Available ==
    IF ~({1,2,3} \subseteq handled) THEN {1,2,3} \ handled
    ELSE IF WaitingForVotes THEN {4}
    ELSE IF ~({5,6} \subseteq handled) THEN {5,6} \ handled
    ELSE {7}
TraceNext ==
    /\ p.local = 0
    /\ IF history = <<>> THEN SignBeforeDrain ELSE \E action \in Available : HandleInput(action)
    /\ Compatible'
Report ==
    IF p.local = 1 /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
========================================================================
