----------------------- MODULE RecoveryRoundsTrace -----------------------
EXTENDS RosterPower, RecoveryRules, TLC, TraceData

\* One height, two rounds and one block X on G0. A, B and C have
\* power 1, 1 and 2. A proposes X. C can repropose the identical X.
VARIABLES old, poll, route, after, latest, depth, inbox, stopped, s, home, rows
vars == <<old,poll,route,after,latest,depth,inbox,stopped,s,home,rows>>
Members == {"A","B","C"}
Live == Members \ stopped
Quorum(keys) == BlockQuorum(1,1,2,keys)
Bit(p) == IF p THEN 1 ELSE 0
Mask(keys) == Bit("A" \in keys) + 2 * Bit("B" \in keys) + 4 * Bit("C" \in keys)
Input == <<old,poll.A,poll.B,poll.C,route,after>>
Stable == poll.A = 5
End == IF Stable THEN 11 ELSE 15
EmptyHome == [disk |-> 0, ready |-> {}, el45 |-> {}, el43 |-> {}, pending |-> {}]
Init ==
    /\ old \in 0..1
    /\ poll \in [A : 0..4,B : 0..4,C : 1..4] \cup {[A |-> 5,B |-> 5,C |-> 5]}
    /\ route \in IF poll.A >= 2 THEN 0..1 ELSE {0}
    /\ after \in {2,4,6,8,10}
    /\ \A v \in Members : after <= 2 + 2 * poll[v]
    /\ Exporting \/ Input \in {SubSeq(log[1],1,6) : log \in Logs}
    /\ latest = 0 /\ depth = 0
    /\ inbox = [tip |-> 42, start |-> 0, generation |-> 0, nonce |-> 0]
    /\ stopped = {} /\ home = EmptyHome /\ rows = <<>>
    /\ s = [votes0 |-> {}, nilVotes |-> {}, commits0 |-> {}, nilCommits |-> {},
            lock0 |-> {}, valid0 |-> {}, entered |-> {}, proposal |-> {}, pol |-> {},
            processed |-> {}, votes |-> {}, commits |-> {}, lock1 |-> {},
            valid1 |-> {}, applied |-> {}, saved |-> [v \in Members |-> {}]]

\* Observe the first child after the prevotes, then select its sibling
\* after all three round-zero precommits. Confirm the sibling after
\* ballot step "after" and before the next poll. No final block moves.
L1(step) ==
    /\ latest' = CASE step = 1 -> old [] step = 2 -> Bit(~Stable) [] OTHER -> latest
    /\ depth' = IF step = after + 1 THEN 1 ELSE depth
    /\ inbox' = IF step = after + 1 /\ latest = 1 THEN AdvanceGeneration(inbox,inbox.tip) ELSE inbox
    /\ stopped' = IF step \in {3,5,7,9,11} /\ inbox'.generation = 1
                  THEN stopped \cup {v \in Members : 3 + 2 * poll[v] = step}
                  ELSE stopped

\* B's proposal timer fires. A sees the X prevotes from A+C.
\* B and C see C's X and B's nil. This starts a prevote wait, but
\* neither can lock X before that wait expires.
FirstBallot == s' = [s EXCEPT !.votes0 = {"A","C"}, !.nilVotes = {"B"}]
FirstLocks ==
    LET received(v) == IF v = "A" THEN {"A","C"} ELSE {"B","C"}
        yes == {v \in Members : Quorum(received(v) \cap s.votes0)}
        any == {v \in Members : Quorum(received(v) \cap (s.votes0 \cup s.nilVotes))}
    IN /\ any = Members
       /\ s' = [s EXCEPT !.commits0 = yes, !.nilCommits = any \ yes,
                         !.pol = yes, !.lock0 = yes, !.valid0 = yes]

\* C learns A's delayed prevote after signing nil. The mixed set A+C
\* at A and the nil quorum B+C at B and C both enable precommit wait.
\* When the timers expire C uses its valid block with POLRound zero.
ChangeRound ==
    LET received(v) == IF v = "A" THEN {"A","C"} ELSE {"B","C"}
        signed == s.commits0 \cup s.nilCommits
        ready == {v \in Live : Quorum(received(v) \cap signed)
                             /\ ~Quorum(received(v) \cap s.commits0)}
        learned == IF Quorum(s.votes0) THEN {"C"} ELSE {}
        leader == ready \cap learned
    IN /\ leader = {"C"}
       /\ s' = [s EXCEPT !.entered = ready, !.pol = @ \cup learned,
                         !.valid0 = @ \cup learned, !.proposal = ready \ {"A"},
                         !.processed = leader, !.votes = leader]

\* B already has X but lacks the old prevote quorum until A's vote
\* arrives. A prevotes the lock even on a proposal timeout (route 1).
PrevoteAgain ==
    LET fresh == Live \cap (s.entered \ s.votes)
        proposed == s.proposal \cup (IF route = 0 THEN fresh \cap {"A"} ELSE {})
        evidence == s.pol \cup (IF Quorum(s.votes0) THEN fresh \cap {"B"} ELSE {})
        judged == (fresh \cap proposed \cap evidence) \ s.lock0
        locked == fresh \cap s.lock0
    IN s' = [s EXCEPT !.pol = evidence, !.proposal = proposed,
                      !.processed = @ \cup judged, !.votes = @ \cup judged \cup locked]

\* Deliver queued votes even after a sender has stopped. A can relock X
\* after the scheduled prevote wait with no round-one proposal. Its
\* ValidRound then stays at zero until commit.
Relock ==
    LET enough == IF Quorum(s.votes) THEN Live ELSE {}
        accepted == enough \cap (s.proposal \cup s.lock0)
    IN s' = [s EXCEPT !.commits = accepted, !.lock1 = accepted,
                      !.lock0 = @ \ accepted, !.valid0 = @ \ (enough \cap s.proposal),
                      !.valid1 = accepted \cap s.proposal]

\* Own precommit first, then A, B, C. Retain the first sufficient set.
Seen(v) ==
    LET one == s.commits \cap {v,"A"}
        two == s.commits \cap {v,"A","B"}
    IN IF Quorum(one) THEN one ELSE IF Quorum(two) THEN two ELSE s.commits
Decide ==
    LET done == IF Quorum(s.commits) THEN Live ELSE {}
    IN s' = [s EXCEPT !.applied = done, !.lock0 = @ \ done, !.valid0 = @ \ done,
                      !.lock1 = @ \ done, !.valid1 = @ \ done,
                      !.saved = [v \in Members |-> IF v \in done THEN Seen(v) ELSE {}]]

Consensus(step) ==
    CASE step = 1 -> FirstBallot
      [] step = 2 -> FirstLocks
      [] step = 4 -> ChangeRound
      [] step = 6 -> PrevoteAgain
      [] step = 8 -> Relock
      [] step = 10 -> Decide
      [] OTHER -> UNCHANGED s

\* The same restart boundary as RecoveryQuorum. A supplied first G1
\* decision changes EL fork choice before the new ABCI state is durable.
Restart(step) ==
    IF step <= 11 THEN UNCHANGED home
    ELSE /\ stopped = Members /\ inbox.generation = 1
         /\ CASE step = 12 -> home' = [EmptyHome EXCEPT !.disk = inbox.start, !.el45 = s.applied]
              [] step = 13 -> home' = [home EXCEPT !.ready = Members]
              [] step = 14 -> /\ home.ready = Members
                              /\ home' = [home EXCEPT !.el45 = {}, !.el43 = Members, !.pending = Members]
              [] step = 15 -> /\ home.pending = Members
                              /\ home' = [home EXCEPT !.disk = @ + 1, !.pending = {}]

Observation ==
    <<Mask(stopped),Mask(s.votes0),Mask(s.nilVotes),Mask(s.commits0),Mask(s.nilCommits),
      Mask(s.lock0),Mask(s.valid0),Mask(s.entered),Mask(s.proposal),Mask(s.pol),
      Mask(s.processed),Mask(s.votes),Mask(s.commits),Mask(s.lock1),Mask(s.applied),
      Mask(s.saved.A),Mask(s.saved.B),Mask(s.saved.C),Mask(s.valid1),latest,depth,inbox.generation,
      Bit(depth = 0),home.disk,Mask(home.ready),Mask(home.el45),Mask(home.el43),Mask(home.pending)>>
Next ==
    /\ Len(rows) < End /\ UNCHANGED <<old,poll,route,after>>
    /\ LET step == Len(rows)+1
       IN /\ L1(step) /\ Consensus(step) /\ Restart(step)
          /\ rows' = Append(rows,Input \o <<step>> \o Observation')
    /\ Exporting \/ \E log \in Logs :
          Len(rows') <= Len(log) /\ rows' = SubSeq(log,1,Len(rows'))

\* Independent cutoff calculation. C has half the power, so every
\* sufficient set contains C and at least one other key. C always
\* sends its second prevote before its first possible stop.
Remaining(k) == {v \in Members : poll[v] > k}
From(n,first,keys) == IF n >= first THEN keys ELSE {}
RoundOrder ==
    LET n == Len(rows)
        g == Bit(n > after /\ ~Stable)
        small == {"A","B"}
        r0 == From(n,2,{"A"})
        reuse == From(n,4,{"C"})
        late == From(n,6,Remaining(1) \cap small)
        receivers == From(n,4,Remaining(0) \ {"A"})
        hasX == receivers \cup (IF route = 0 THEN late \cap {"A"} ELSE {})
        signers == IF late # {} THEN From(n,8,Remaining(2)) ELSE {}
        done == IF "C" \in signers /\ signers \cap small # {}
                THEN From(n,10,Remaining(3)) ELSE {}
        \* A and B receive C last. C can stop at A+C before B arrives.
        saved(v) == IF v \notin done THEN {}
                    ELSE IF v = "C" /\ "A" \in signers THEN {"A","C"} ELSE signers
    IN /\ latest = CASE n = 0 -> 0 [] n = 1 -> old [] OTHER -> Bit(~Stable)
       /\ depth = Bit(n > after)
       /\ inbox = [tip |-> 42, start |-> 42*g, generation |-> g, nonce |-> g]
       /\ stopped = {v \in Members : 3 + 2 * poll[v] <= n}
       /\ s.votes0 = From(n,1,{"A","C"}) /\ s.nilVotes = From(n,1,{"B"})
       /\ s.commits0 = r0 /\ s.nilCommits = From(n,2,{"B","C"})
       /\ s.entered = From(n,4,Remaining(0))
       /\ s.pol = r0 \cup reuse \cup (late \cap {"B"})
       /\ s.proposal = hasX
       /\ s.processed = reuse \cup (late \cap {"B"})
       /\ s.votes = reuse \cup late /\ s.commits = signers
       /\ s.lock0 = r0 \ signers /\ s.lock1 = signers \ done
       /\ s.valid0 = (r0 \cup reuse) \ ((signers \cap hasX) \cup done)
       /\ s.valid1 = (signers \cap hasX) \ done
       /\ s.applied = done /\ s.saved = [v \in Members |-> saved(v)]
       /\ s.lock0 \cap s.lock1 = {}
       /\ s.valid0 \cap s.valid1 = {}
       /\ s.commits \subseteq s.votes
       /\ \A v \in Members :
            /\ s.saved[v] \subseteq s.commits
            /\ Quorum(s.saved[v]) <=> v \in s.applied
       /\ n <= 11 => home = EmptyHome
       /\ n >= 12 => /\ ~Stable /\ stopped = Members
                     /\ home.disk = IF n = 15 THEN 43 ELSE 42
                     /\ home.ready = From(n,13,Members)
                     /\ home.el45 = IF n < 14 THEN done ELSE {}
                     /\ home.el43 = From(n,14,Members)
                     /\ home.pending = IF n = 14 THEN Members ELSE {}
       /\ n > 0 => rows[n] = Input \o <<n>> \o Observation

RoundsSpec == Init /\ [][Next]_vars /\ WF_vars(Next)
RoundsProgress ==
    /\ [][/\ stopped \subseteq stopped'
          /\ (s'.entered \ s.entered) \cap stopped = {}
          /\ (s'.votes \ s.votes) \cap stopped = {}
          /\ (s'.commits \ s.commits) \cap stopped = {}
          /\ (s'.applied \ s.applied) \cap stopped = {}]_vars
    /\ ((Exporting /\ rows = <<>>) ~> (Len(rows) = End /\ (Stable \/ home.disk = 43)))
RoundReport ==
    IF Len(rows) = End /\ (Exporting \/ rows \in Logs)
    THEN PrintT("ETNA " \o ToString(rows)) ELSE TRUE
==========================================================================
