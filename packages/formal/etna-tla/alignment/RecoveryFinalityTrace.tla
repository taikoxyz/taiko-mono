--------------------- MODULE RecoveryFinalityTrace ---------------------
EXTENDS RecoveryCommittee, TLC, TraceData

\* G1 at 130. The application limit is four, so only a witness for
\* checkpoint 127 can extend 126 to 131. Everyone sees inclusion.
\* early identifies peers whose own L1 already reports finality.
VARIABLES mode, early, poll, s, rows
vars == <<mode,early,poll,s,rows>>
Input == <<mode,Mask(early),poll>>
First ==
    LET h127 == StartSet(Fallback)
        h128 == Advance(h127,Fallback)
        h129 == Advance(h128,Signing(mode,129))
        h130 == Advance(h129,Signing(mode,130))
    IN Advance(h130,Signing(mode,131))
Ballot(cur,local) ==
    [phase |-> "read", cur |-> cur, local |-> local, view |-> {}, matched |-> {},
     prepared |-> 0, full |-> FALSE, accepted |-> {}, lag |-> {}, empty |-> {},
     votes |-> {}, nilPV |-> {}, timedOut |-> FALSE,
     locked |-> {}, commits |-> {}, nilPC |-> {},
     hot |-> {}, cold |-> {}, waited |-> {}, ahead |-> {}, trusted |-> {},
     applied |-> {}, committed |-> {}, seen |-> {}, confirmed |-> {},
     anchored |-> {}, pruned |-> {}]
Init ==
    /\ mode \in 0..4 /\ early \in SUBSET Peers /\ poll \in 0..1
    /\ Exporting \/ Input \in {SubSeq(log[1],1,3) : log \in Logs}
    /\ rows = <<>> /\ s = Ballot(First,early)
Round == Len(rows)
Voters == Eligible(s.cur.power)
Read ==
    \* All peers already trust 126. Polling the next finalized record
    \* is independent of using a newer finalized header in the proposal.
    LET ok == IF poll = 1 THEN s.local ELSE {}
    IN s' = [s EXCEPT !.phase = "prepare", !.view = s.local, !.matched = ok, !.trusted = ok]
Prepare ==
    LET actor == s.cur.proposer
    IN s' = [s EXCEPT !.phase = "process", !.prepared = actor,
                      !.full = actor \in {Mask({i}) : i \in s.local}]
Process ==
    \* Even a placeholder is signed and sent through ProcessProposal.
    s' = [s EXCEPT !.phase = "vote",
                   !.accepted = IF s.full THEN s.local ELSE {},
                   !.lag = IF s.full THEN Peers \ s.local ELSE {},
                   !.empty = IF s.full THEN {} ELSE Peers]
Prevote ==
    LET v == s.accepted \cap Voters
        nil == Voters \ v
    IN s' = [s EXCEPT !.votes = v, !.nilPV = nil,
             !.phase = IF EnoughFor(s.cur.power,v) \/ EnoughFor(s.cur.power,nil)
                       THEN "precommit" ELSE "timeout"]
Timeout ==
    /\ EnoughFor(s.cur.power,s.votes \cup s.nilPV)
    /\ s' = [s EXCEPT !.phase = "precommit", !.timedOut = TRUE]
Precommit ==
    \* All peers receive the same prevotes. An observer can lock a
    \* complete block it rejected locally without signing a vote for it.
    LET lock == EnoughFor(s.cur.power,s.votes)
    IN s' = [s EXCEPT !.phase = "decide", !.locked = IF lock THEN Peers ELSE {},
                      !.commits = IF lock THEN Voters ELSE {},
                      !.nilPC = IF lock THEN {} ELSE Voters]
Decide ==
    /\ EnoughFor(s.cur.power,s.commits \cup s.nilPC)
    /\ s' = [s EXCEPT !.phase = IF EnoughFor(s.cur.power,s.commits) THEN "hot" ELSE "retry"]
Hot ==
    \* Deliver to validators first. For each recipient, SaveBlock
    \* persists both commits before the local FinalizeBlock starts.
    \* At the barrier every recipient has the block. Only peers with
    \* a cached verdict have also advanced the app and Comet state.
    LET hit == s.accepted
    IN s' = [s EXCEPT !.phase = IF hit = Peers THEN "finish" ELSE "wait",
                      !.seen = s.commits, !.confirmed = Eligible(Signing(mode,130)),
                      !.hot = hit, !.committed = hit, !.applied = hit,
                      !.anchored = hit, !.pruned = hit]
Wait ==
    LET missing == Peers \ s.hot
    IN /\ missing \cap s.local = {}
       /\ s' = [s EXCEPT !.phase = "release", !.waited = missing, !.cold = missing,
                         !.ahead = s.committed]
Release ==
    \* The same pending call resumes when its own L1 advances.
    s' = [s EXCEPT !.phase = "finish", !.local = s.local \cup s.waited]
Finish ==
    /\ s.cold \subseteq s.local
    /\ s' = [s EXCEPT !.phase = "trust", !.applied = @ \cup s.cold,
                      !.committed = @ \cup s.cold,
                      !.anchored = @ \cup s.cold, !.pruned = @ \cup s.cold]
Trust ==
    /\ s.committed = Peers
    /\ s' = [s EXCEPT !.phase = "record", !.trusted = s.local]
\* Round-end samples use the common height after all files agree.
Shared(peers) == IF peers = Peers THEN 127 ELSE 126
Observation ==
    Input \o <<Round,Code(s.cur.power),s.cur.proposer,Bit(s.full),
        Mask(s.votes),Mask(s.nilPV),Mask(s.commits),Mask(s.nilPC),Mask(s.locked),
        Mask(s.applied),Mask(s.seen),Mask(s.confirmed),Code(Signing(mode,132)),
        Code(Signing(mode,133)),Mask(s.view),Mask(s.matched),s.prepared,
        Mask(s.accepted),Mask(s.lag),Mask(s.empty),Mask(s.hot),Mask(s.cold),
        Mask(s.waited),Mask(s.ahead),Mask(s.committed),Mask(s.trusted),
        Shared(s.anchored),Shared(s.pruned),Code(Signing(mode,133))>>
Retry ==
    /\ Round = 0
    /\ rows' = Append(rows,Observation)
    /\ s' = [Ballot(Advance(s.cur,s.cur.power),s.local \cup Voters) EXCEPT !.trusted = s.trusted]
Next ==
    /\ UNCHANGED <<mode,early,poll>>
    /\ IF s.phase \in {"record","retry"}
       THEN /\ IF s.phase = "retry" THEN Retry
               ELSE /\ rows' = Append(rows,Observation) /\ s' = [s EXCEPT !.phase = "done"]
            /\ Exporting \/ \E log \in Logs :
                 Len(rows') <= Len(log) /\ rows' = SubSeq(log,1,Len(rows'))
       ELSE /\ UNCHANGED rows
            /\ CASE s.phase = "read" -> Read
                 [] s.phase = "prepare" -> Prepare
                 [] s.phase = "process" -> Process
                 [] s.phase = "vote" -> Prevote
                 [] s.phase = "timeout" -> Timeout
                 [] s.phase = "precommit" -> Precommit
                 [] s.phase = "decide" -> Decide
                 [] s.phase = "hot" -> Hot
                 [] s.phase = "wait" -> Wait
                 [] s.phase = "release" -> Release
                 [] s.phase = "finish" -> Finish
                 [] s.phase = "trust" -> Trust
                 [] s.phase = "done" -> FALSE

\* A direct check using the fixture addresses and effective rosters.
\* At total power three, every positive-power key is necessary.
FinalityOrder ==
    LET n == IF s.phase = "done" THEN Round - 1 ELSE Round
        power == CASE mode = 0 -> Fallback [] mode = 2 -> AC [] OTHER -> BC
        members == Eligible(power)
        leader == << <<1,2>>, <<4,2>>, <<4,4>>, <<2,4>>, <<4,4>> >>[mode+1][n+1]
        view == IF n = 0 THEN early ELSE early \cup members
        full == \E i \in view : Mask({i}) = leader
        yes == IF full THEN view ELSE {}
        v == members \cap yes
        win == members \subseteq view
        lag == Peers \ view
        acted == s.phase \in {"wait","release","finish","trust","record","done"}
        saved == s.phase \in {"trust","record","done"}
    IN /\ n \in 0..1 /\ s.cur.power = power /\ s.cur.bounded
       /\ s.cur.proposer = leader
       /\ (n = 1) => ~(members \subseteq early)
       /\ s.local = IF s.phase \in {"finish","trust","record","done"} THEN Peers ELSE view
       /\ s.phase = "read" => s.trusted = IF n = 1 /\ poll = 1 THEN early ELSE {}
       /\ s.phase # "read" =>
             /\ s.view = view /\ s.matched = IF poll = 1 THEN view ELSE {}
             /\ s.trusted = IF s.phase \in {"record","done"} THEN Peers ELSE s.matched
       /\ s.phase \notin {"read","prepare"} => (s.prepared = leader /\ s.full = full)
       /\ s.phase \notin {"read","prepare","process"} =>
             /\ s.accepted = yes /\ s.lag = IF full THEN lag ELSE {}
             /\ s.empty = IF full THEN {} ELSE Peers
       /\ s.phase \notin {"read","prepare","process","vote"} =>
             /\ s.votes = v /\ s.nilPV = members \ v
             /\ s.phase = "timeout" => (v # {} /\ v # members)
       /\ s.timedOut = (v # {} /\ v # members /\
             (acted \/ s.phase \in {"precommit","decide","hot","retry"}))
       /\ (acted \/ s.phase \in {"decide","hot","retry"}) =>
             /\ s.locked = IF win THEN Peers ELSE {}
             /\ s.commits = IF win THEN members ELSE {}
             /\ s.nilPC = IF win THEN {} ELSE members
       /\ s.phase = "retry" => ~win
       /\ (acted \/ s.phase = "hot") => win
       /\ s.hot = IF acted THEN view ELSE {}
       /\ s.phase = "wait" => lag # {}
       /\ s.waited = IF acted /\ s.phase # "wait" THEN lag ELSE {}
       /\ s.cold = s.waited
       /\ s.ahead = IF s.waited = {} THEN {} ELSE members
       /\ s.committed = IF saved THEN Peers ELSE s.hot
       /\ s.applied = s.committed
       /\ s.seen = IF acted THEN members ELSE {}
       /\ s.confirmed = s.seen
       /\ s.anchored = s.committed
       /\ s.pruned = s.anchored
FinalitySpec == Init /\ [][Next]_vars /\ WF_vars(Next)
FinalityProgress ==
    /\ [][s.local \subseteq s'.local /\ s.committed \subseteq s'.committed
           /\ s.trusted \subseteq s'.trusted]_vars
    /\ ((Exporting /\ rows = <<>>) ~> (s.phase = "done" /\ s.committed = Peers))
FinalityReport ==
    IF s.phase = "done" /\ (Exporting \/ rows \in Logs)
    THEN PrintT("ETNA " \o ToString(rows)) ELSE TRUE
==========================================================================
