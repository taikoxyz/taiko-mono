-------------------------- MODULE LateInputs --------------------------
EXTENDS WaitInputs
VARIABLE route

LateStart ==
    /\ Init /\ Mode = 3 /\ cfg.b42 \in {2,3}
    /\ route \in {2,3,4}

\* A's round-zero proposal has yet to reach B. Run B to its Y prevote
\* if possible. On route 2 defer delivery of the deciding precommit
\* until A has inspected Y. On routes 3 and 4 let B decide first.
\* Only route 3 gives A the commit before the proposal.
Schedule ==
    IF p.stage = "checking" THEN Inspect
    ELSE IF p.peer = "none" THEN PeerVote
    ELSE IF p.mail = "empty" THEN Queue
    ELSE IF ENABLED FinishZero THEN FinishZero
    ELSE IF p.round = 1 /\ "B" \notin p.second THEN VoteY /\ "B" \in p'.second
    ELSE IF Decision # "none" /\ f.received = "none" THEN Deliver
    ELSE IF p.stage = "waiting" THEN
        IF route # 2 /\ Decision = "none" THEN Decide42 ELSE Restore
    ELSE IF p.stage = "ready" THEN Return
    ELSE IF p.mail = "queued" THEN Drain
    ELSE IF route # 3 /\ p.local = 0 THEN Join
    ELSE IF route # 3 /\ p.retry = "none" THEN VoteY
    ELSE IF Decision = "none" THEN Decide42
    ELSE IF ~Learned THEN Learn
    ELSE IF f.gate = "unchecked" THEN CheckAnchor ELSE Apply

Mask(votes) == (IF "A" \in votes THEN 1 ELSE 0) + (IF "B" \in votes THEN 2 ELSE 0)
LateColumns(peer,offset) ==
    <<IF p.first.value = "X" THEN 1 ELSE 0,
      IF "B" \in p.second THEN 1 ELSE 0,
      peer,
      p.local, IF p.retry = "Y" THEN 1 ELSE 0, Applied + offset,
      IF Applied = 41 THEN 0 ELSE IF f.blocks[1] = "X" THEN 1 ELSE 2>>

LateEvent ==
    CASE p.mail # "queued" /\ p'.mail = "queued" -> 1
          [] "B" \notin p.second /\ "B" \in p'.second -> 2
          [] f.received # f'.received -> 3
          [] p.first # p'.first -> 4
          [] p.retry # p'.retry -> 5
          [] ~Learned /\ Learned' /\ p.local = 0 -> 6
          [] Applied' = 42 -> 7
          [] OTHER -> 0
=======================================================================
