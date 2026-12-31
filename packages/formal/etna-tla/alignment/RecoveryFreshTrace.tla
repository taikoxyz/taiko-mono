----------------------- MODULE RecoveryFreshTrace -----------------------
EXTENDS RosterPower, RecoveryRules, TLC, TraceData

\* In the absence of A's delayed prevote, C has no valid block to
\* repropose. A has locked X. B and C see C's new proposal first.
VARIABLES old, selected, route, after, stop, latest, depth, inbox, halted, s, home, rows
vars == <<old,selected,route,after,stop,latest,depth,inbox,halted,s,home,rows>>
Input == <<old,selected,route,after,stop>>
Members == {"A","B","C"}
BC == {"B","C"}
Quorum(keys) == BlockQuorum(1,1,2,keys)
Bit(p) == IF p THEN 1 ELSE 0
Mask(keys) == Bit("A" \in keys) + 2 * Bit("B" \in keys) + 4 * Bit("C" \in keys)
End == IF selected = 0 THEN 14 ELSE 18
EmptyHome == [disk |-> 0, ready |-> {}, el45 |-> {}, el43 |-> {}, pending |-> {}]
Init ==
    /\ old \in 0..1 /\ selected \in 0..1 /\ after \in {2,4,6,8,10}
    /\ route \in IF selected = 1 /\ after = 2 THEN {0,4} ELSE 0..8
    /\ stop \in CASE selected = 0 \/ after = 2 \/ route < 3 -> {0}
                  [] route < 6 -> {0,1}
                  [] route = 6 -> {0,1,2}
                  [] OTHER -> {0,2}
    /\ Exporting \/ Input \in {SubSeq(log[1],1,5) : log \in Logs}
    /\ latest = 0 /\ depth = 0 /\ halted = {}
    /\ inbox = [tip |-> 42, start |-> 0, generation |-> 0, nonce |-> 0]
    /\ rows = <<>> /\ home = EmptyHome
    /\ s = [votes0 |-> {}, commits0 |-> {}, entered |-> {}, built |-> FALSE,
            empty |-> FALSE, processed |-> {}, votesX |-> {}, votesY |-> {}, nilVotes |-> {},
            commits |-> {}, nilCommits |-> {}, lockX |-> {}, lockY |-> {},
            validX |-> {}, validY |-> {}, waitPV |-> FALSE, waitCommit |-> FALSE,
            parts |-> {}, header |-> FALSE, nilRead |-> FALSE, applied |-> {},
            saved |-> {}, nilSeen |-> FALSE, superseded |-> {}, placeholder |-> {},
            cold |-> {}, disk6 |-> {}, mixed |-> FALSE, enteredTwo |-> FALSE,
            prevotedTwo |-> FALSE, prevoteTwoX |-> FALSE]

\* The selection changes at the same L1 height. Polling is separate
\* from the decision to build against the latest finalized L1 block.
L1(step) ==
    /\ latest' = CASE step = 1 -> old [] step = 2 -> selected [] OTHER -> latest
    /\ depth' = IF step = after + 1 THEN 1 ELSE depth
    /\ inbox' = IF step = after + 1 /\ latest = 1 THEN AdvanceGeneration(inbox,inbox.tip) ELSE inbox
    /\ halted' = CASE inbox'.generation = 1 /\ step = 11 /\ stop = 1 -> {"A"}
                    [] inbox'.generation = 1 /\ step = 13 /\ stop = 2 -> {"A"}
                    [] inbox'.generation = 1 /\ step = 14 -> Members
                    [] OTHER -> halted

\* Only A receives both X prevotes in round zero. B votes nil on
\* timeout. B and C expire their mixed prevote wait before any POL.
FirstLocks ==
    LET received(v) == IF v = "A" THEN {"A","C"} ELSE BC
        yes == {v \in Members : Quorum(received(v) \cap s.votes0)}
    IN s' = [s EXCEPT !.commits0 = yes, !.lockX = yes, !.validX = yes]

\* The mixed precommit quorum at A and the nil quorum at B and C
\* each start a timer. C builds once the three timeouts have fired.
Build ==
    LET empty == inbox.generation = 1
    IN /\ Quorum(s.commits0 \cup {"C"}) /\ Quorum(BC \ s.commits0)
       /\ "C" \notin s.validX
       /\ s' = [s EXCEPT !.entered = Members, !.built = TRUE, !.empty = empty,
                         !.parts = {"C"}, !.processed = {"C"},
                         !.votesY = IF empty THEN {} ELSE {"C"},
                         !.nilVotes = IF empty THEN {"C"} ELSE {},
                         !.superseded = IF empty THEN {"C"} ELSE {}]

\* A prevotes X even if it receives the full proposal. A's vote
\* carries no fresh ProcessProposal verdict. B judges the new block.
Prevote ==
    LET delivered == IF route = 0 THEN {"A","B"} ELSE {"B"}
    IN s' = [s EXCEPT !.header = "A" \in delivered, !.parts = @ \cup delivered,
                      !.processed = @ \cup (delivered \ s.lockX), !.votesX = s.lockX,
                      !.votesY = IF s.empty THEN {} ELSE @ \cup {"B"},
                      !.nilVotes = IF s.empty THEN @ \cup {"B"} ELSE {},
                      !.placeholder = IF s.empty THEN {"B"} ELSE {}]

\* A higher round quorum unlocks X. A can precommit Y only once it
\* has the parts. A nil quorum needs no parts and leaves ValidRound.
RelayPrevotes ==
    LET yes == Quorum(s.votesY)
        nil == Quorum(s.nilVotes)
        lock == IF yes THEN s.parts ELSE {}
    IN /\ yes \/ nil
       /\ s' = [s EXCEPT !.lockX = {}, !.lockY = lock,
                         !.validX = @ \ lock, !.validY = lock,
                         !.commits = lock, !.nilCommits = IF nil THEN Members ELSE {},
                         !.waitPV = yes /\ "A" \notin lock]

\* A complete block and the QC must meet at the same running peer.
\* FinalizeBlock validates cold at any peer without a prior verdict.
\* The observed step includes the following Commit to the G0 store.
Apply(st,recipients) ==
    LET done == (recipients \ halted) \cap st.parts
        atA == "A" \in done
    IN [st EXCEPT !.applied = @ \cup done,
                  !.cold = @ \cup (done \ st.processed), !.disk6 = @ \cup done,
                  !.lockY = @ \ done, !.validX = @ \ done, !.validY = @ \ done,
                  !.saved = IF atA THEN st.commits ELSE @,
                  !.nilSeen = IF atA THEN st.nilRead ELSE @,
                  !.waitCommit = "A" \in recipients /\ ~atA]

\* Route 1 receives Y before the prevote wait expires. Route 2
\* receives it after the nil precommit. In route 5 the QC arrives
\* first, so the signed nil has not entered the local VoteSet.
Decide ==
    LET early == route \in {1,2}
        yes == s.waitPV /\ route = 1
        nil == s.waitPV /\ ~yes
        local == [s EXCEPT !.header = @ \/ early,
                           !.parts = IF early THEN Members ELSE @, !.waitPV = FALSE,
                           !.commits = IF yes THEN @ \cup {"A"} ELSE @,
                           !.nilCommits = IF nil THEN @ \cup {"A"} ELSE @,
                           !.nilRead = nil /\ route # 5]
        qc == Quorum(local.commits \cap BC)
    IN /\ qc \/ Quorum(local.nilCommits \cap BC)
       /\ IF route >= 6
          THEN LET seen == local.commits \cap {"C"}
                   mixed == Quorum(seen \cup local.nilCommits) /\ ~Quorum(seen)
                   others == Apply(local,BC)
               IN /\ qc /\ local.nilRead
                  /\ s' = [others EXCEPT !.mixed = mixed]
          ELSE s' = IF qc THEN Apply(local,Members) ELSE local

LateHeader ==
    s' = [s EXCEPT !.header = @ \/ (route = 3 /\ "A" \notin halted)]

\* A has signed nil in round one. Together with C's vote for Y this
\* starts a timer. Its expiry makes A propose its old valid X with POL 0.
\* B's precommit for Y arrives before the prevote, after a proposal
\* timeout, or after A processes X. All three still need the parts for Y.
ChangeAgain ==
    IF "A" \in halted THEN UNCHANGED s
    ELSE /\ s.mixed /\ "A" \in s.validX /\ "A" \notin s.lockX
         /\ s' = [s EXCEPT !.mixed = FALSE, !.enteredTwo = TRUE,
                           !.prevotedTwo = route # 6, !.prevoteTwoX = route = 8,
                           !.waitCommit = Quorum(s.commits \cap BC)]

LateParts ==
    IF s.waitCommit /\ "A" \notin halted'
    THEN s' = Apply([s EXCEPT !.parts = @ \cup {"A"}],{"A"})
    ELSE UNCHANGED s

Consensus(step) ==
    CASE step = 1 -> s' = [s EXCEPT !.votes0 = {"A","C"}]
      [] step = 2 -> FirstLocks
      [] step = 4 -> Build
      [] step = 6 -> Prevote
      [] step = 8 -> RelayPrevotes
      [] step = 10 -> Decide
      [] step = 12 -> IF route >= 6 THEN ChangeAgain ELSE LateHeader
      [] step = 13 -> LateParts
      [] OTHER -> UNCHANGED s

Restart(step) ==
    IF step <= 14 THEN UNCHANGED home
    ELSE /\ halted = Members /\ inbox.generation = 1
         /\ CASE step = 15 -> home' = [EmptyHome EXCEPT !.disk = inbox.start, !.el45 = s.disk6]
              [] step = 16 -> home' = [home EXCEPT !.ready = Members]
              [] step = 17 -> /\ home.ready = Members
                              /\ home' = [home EXCEPT !.el45 = {}, !.el43 = Members, !.pending = Members]
              [] step = 18 -> /\ home.pending = Members
                              /\ home' = [home EXCEPT !.disk = @ + 1, !.pending = {}]

Observation ==
    <<Mask(halted),Mask(s.votes0),Mask(s.commits0),Mask(s.entered),Bit(s.built),
      Bit(s.empty),Mask(s.processed),Mask(s.votesX),Mask(s.votesY),Mask(s.nilVotes),
      Mask(s.commits),Mask(s.nilCommits),Mask(s.lockX),Mask(s.lockY),Mask(s.validX),
      Mask(s.validY),Bit(s.waitPV),Bit(s.waitCommit),Mask(s.applied),Mask(s.saved),
      Bit(s.nilSeen),Bit(s.header),Mask(s.superseded),Mask(s.placeholder),Mask(s.cold),
      Mask(s.disk6),Bit(s.mixed),Bit(s.enteredTwo),Bit(s.prevotedTwo),Bit(s.prevoteTwoX),
      latest,depth,inbox.generation,Bit(depth = 0),home.disk,Mask(home.ready),
      Mask(home.el45),Mask(home.el43),Mask(home.pending)>>
Next ==
    /\ Len(rows) < End /\ UNCHANGED <<old,selected,route,after,stop>>
    /\ LET step == Len(rows)+1
       IN /\ L1(step) /\ Consensus(step) /\ Restart(step)
          /\ rows' = Append(rows,Input \o <<step>> \o Observation')
    /\ Exporting \/ \E log \in Logs :
          Len(rows') <= Len(log) /\ rows' = SubSeq(log,1,Len(rows'))

\* A closed calculation from the delivery schedule, independent of
\* Apply and the quorum helper. The old worker freezes at its last
\* reading if the generation changes while A is waiting for parts.
When(p,keys) == IF p THEN keys ELSE {}
FreshOrder ==
    LET n == Len(rows)
        g == Bit(n > after /\ selected = 1)
        refused == selected = 1 /\ after = 2
        original == When(n >= 2,{"A"})
        judged == When(n >= 4,{"C"}) \cup When(n >= 6,{"B"})
        header == CASE route = 0 -> n >= 6
                    [] route \in {1,2} -> n >= 10
                    [] OTHER -> n >= 12 /\ route = 3 /\ stop = 0
        got == (header /\ route < 3) \/ (n >= 13 /\ route >= 3 /\ ~refused /\ stop = 0)
        decided == n >= 10 /\ ~refused
        second == route \in 6..8 /\ n >= 12 /\ stop # 1
        mixed == route \in 6..8 /\ n >= 10 /\ ~second
        done == When(decided,BC \cup When(got,{"A"}))
        signed == When(n >= 8 /\ ~refused,BC) \cup
                  When(~refused /\ ((route = 0 /\ n >= 8) \/ (route = 1 /\ n >= 10)),{"A"})
        nil == When(n >= 8 /\ refused,Members) \cup When(decided /\ route >= 2,{"A"})
        locked == signed \ done
        cold == done \ BC
    IN /\ latest = CASE n = 0 -> 0 [] n = 1 -> old [] OTHER -> selected
       /\ depth = Bit(n > after)
       /\ inbox = [tip |-> 42, start |-> 42*g, generation |-> g, nonce |-> g]
       /\ halted = When((n >= 11 /\ stop = 1) \/ (n >= 13 /\ stop = 2),{"A"})
                    \cup When(n >= 14 /\ selected = 1,Members)
       /\ s.votes0 = When(n >= 1,{"A","C"}) /\ s.commits0 = original
       /\ s.entered = When(n >= 4,Members) /\ s.built = (n >= 4)
       /\ s.empty = (refused /\ n >= 4)
       /\ s.processed = judged /\ s.parts = judged \cup When(got,{"A"})
       /\ s.superseded = When(refused /\ n >= 4,{"C"})
       /\ s.placeholder = When(refused /\ n >= 6,{"B"})
       /\ s.votesX = When(n >= 6,{"A"})
       /\ s.votesY = When(~refused,judged) /\ s.nilVotes = When(refused,judged)
       /\ s.commits = signed /\ s.nilCommits = nil
       /\ s.lockX = When(n < 8,original) /\ s.lockY = locked
       /\ s.validX = original \ (locked \cup done) /\ s.validY = locked
       /\ s.waitPV = (n \in {8,9} /\ ~refused /\ route # 0)
       /\ s.waitCommit = (decided /\ ~got /\ ~mixed)
       /\ s.mixed = mixed /\ s.enteredTwo = second
       /\ s.prevotedTwo = (second /\ route \in {7,8})
       /\ s.prevoteTwoX = (second /\ route = 8)
       /\ s.header = header /\ s.applied = done /\ s.cold = cold /\ s.disk6 = done
       /\ s.saved = When("A" \in done,signed)
       /\ s.nilSeen = ("A" \in done /\ route >= 2 /\ route # 5)
       /\ s.nilRead = (decided /\ route >= 2 /\ route # 5)
       /\ s.applied \subseteq s.parts /\ s.cold \cap s.processed = {}
       /\ n <= 14 => home = EmptyHome
       /\ n >= 15 => /\ halted = Members
                     /\ home.disk = IF n = 18 THEN 43 ELSE 42
                     /\ home.ready = When(n >= 16,Members)
                     /\ home.el45 = When(n < 17,done)
                     /\ home.el43 = When(n >= 17,Members)
                     /\ home.pending = When(n = 17,Members)
       /\ n > 0 => rows[n] = Input \o <<n>> \o Observation

FreshSpec == Init /\ [][Next]_vars /\ WF_vars(Next)
FreshProgress ==
    /\ [][/\ halted \subseteq halted'
          /\ "A" \in halted => s'.enteredTwo = s.enteredTwo
          /\ s.enteredTwo => s'.commits = s.commits /\ s'.nilCommits = s.nilCommits
          /\ (s'.parts \ s.parts) \cap halted = {}
          /\ (s'.applied \ s.applied) \cap halted = {}
          /\ (s'.disk6 \ s.disk6) \cap halted = {}]_vars
    /\ ((Exporting /\ rows = <<>>) ~> (Len(rows) = End /\ (selected = 0 \/ home.disk = 43)))
FreshReport ==
    IF Len(rows) = End /\ (Exporting \/ rows \in Logs)
    THEN PrintT("ETNA " \o ToString(rows)) ELSE TRUE
==========================================================================
