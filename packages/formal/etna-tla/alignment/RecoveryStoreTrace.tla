----------------------- MODULE RecoveryStoreTrace -----------------------
EXTENDS RecoveryCommittee, TLC, TraceData

\* Keep the three peers and the round-zero turnover schedule. Two
\* peers commit first. Sample the remaining peer, including FilePV if
\* that key has since left the set. Its block store is ahead of its
\* state store from SaveBlock until the state save after the ABCI reply.
\* At 131 an observer can have a different unfinalized child of the
\* same L1 parent. Child 1 lacks the landing. Child 2 has the same
\* Inbox root as child 0 but a different header. Only 0 becomes final.
VARIABLES mode, who, stop, sibling, s, rows
vars == <<mode,who,stop,sibling,s,rows>>
Input == <<mode,Mask({who}),stop,sibling>>
Step == Len(rows)
Votes(h) == Eligible(Signing(mode,h))
OldVote == IF who \in Votes(130) THEN 130 ELSE IF who \in Votes(129) THEN 129 ELSE 128
Init ==
    /\ mode \in 0..4 /\ who \in Peers /\ stop \in 0..6
    /\ sibling \in 0..2
    /\ sibling = 0 \/ (stop = 0 /\ who \notin Votes(131))
    /\ Exporting \/ Input \in {SubSeq(log[1],1,4) : log \in Logs}
    /\ rows = <<>>
    /\ s = [phase |-> "decide", block |-> 130, comet |-> 130, response |-> 130,
            disk |-> 130, local |-> 130, pending |-> 0, el |-> 130,
            checkpoint |-> 126, floor |-> 126, trust |-> 126 + Bit(sibling = 0),
            tip |-> sibling, latest |-> IF sibling = 1 THEN 126 ELSE 127,
            finalized |-> Bit(sibling = 0), polls |-> 0, accepted |-> 0,
            cur |-> BeforeLimit(mode), last |-> OldVote,
            seen |-> Votes(130), confirmed |-> Votes(129), proposer |-> 0,
            pv |-> {}, pc |-> {}, replay |-> 0, finals |-> 0, commits |-> 0, ack |-> 0]

\* A stop only affects the first application. On restart the same
\* block may have to pass through these actions a second time.
After(k,phase) == IF Step = 0 /\ stop = k THEN "record" ELSE phase
Decide ==
    LET h == s.block + 1
        cur == Advance(s.cur,Signing(mode,h))
        localOK == s.finalized >= h - 130 /\ s.tip = 0
        ready == IF localOK THEN Peers ELSE Peers \ {who}
        votes == Eligible(cur.power) \cap ready
    IN /\ s.comet = s.block /\ s.block = s.local
       /\ cur.proposer \in {Mask({i}) : i \in ready}
       /\ EnoughFor(cur.power,votes)
       /\ s' = [s EXCEPT !.phase = After(0,"execute"), !.block = h,
                         !.cur = cur, !.proposer = cur.proposer, !.accepted = Bit(localOK),
                         !.last = IF who \in votes THEN h ELSE @,
                         !.pv = votes, !.pc = votes, !.seen = votes, !.confirmed = s.seen]
WaitForSibling ==
    \* One pending poll against each unfinalized child. The first moves
    \* only the latest view. The second advances the finalized header.
    /\ s.finalized = 0 /\ s.polls = 0 /\ s.tip # 0
    /\ s' = [s EXCEPT !.phase = "wait", !.tip = 0, !.latest = 127, !.polls = @ + 1]
WaitForFinality ==
    /\ s.finalized = 0 /\ s.polls = 1 /\ s.tip = 0
    /\ s' = [s EXCEPT !.phase = "execute", !.finalized = 1, !.polls = @ + 1]
Execute ==
    /\ s.tip = 0 /\ s.block <= 130 + s.finalized
    /\ s.pending = 0 /\ s.local + 1 = s.block
    /\ s' = [s EXCEPT !.phase = After(1,"result"), !.el = s.block,
                      !.pending = s.block, !.finals = @ + 1]
SaveResult ==
    /\ s.pending = s.block
    /\ s' = [s EXCEPT !.phase = After(2,"save"), !.response = s.block]
SaveApp ==
    /\ s.pending = s.response
    /\ s' = [s EXCEPT !.phase = After(3,"prune"), !.disk = s.pending,
                      !.checkpoint = s.latest]
Prune ==
    \* Commit removes obsolete files only when the retained floor goes
    \* up. A surviving file below the floor is harmless on reopening.
    /\ s.checkpoint > s.local - 4
    /\ s' = [s EXCEPT !.phase = "commit", !.floor = s.checkpoint]
Commit ==
    /\ s.disk = s.pending
    /\ s' = [s EXCEPT !.phase = After(4,"ack"), !.local = s.pending,
                      !.pending = 0, !.commits = @ + 1]
Reply ==
    s' = [s EXCEPT !.phase = After(5,"state"), !.ack = @ + 1]
SaveState ==
    /\ s.response = s.block /\ s.local = s.block
    /\ s' = [s EXCEPT !.phase = "record", !.comet = s.block]

Reopen ==
    \* Discard process-local fields. The EL still holds all the blocks
    \* it executed. Its head can be one block above the last app file.
    /\ s.el >= s.disk
    /\ s' = [s EXCEPT !.phase = "read", !.local = s.disk, !.pending = 0,
                      !.trust = 0, !.finals = 0, !.commits = 0, !.ack = 0,
                      !.proposer = 0, !.pv = {}, !.pc = {}, !.accepted = 0]
Authenticate ==
    LET record == 126 + s.finalized
    IN /\ s.floor <= record /\ record <= s.local
       /\ s' = [s EXCEPT !.phase = "record", !.trust = record]
Handshake ==
    \* Stock Comet's three cases. A saved response alone cannot stand
    \* in for Commit if the app still answers Info at the parent.
    LET todo == s.block - s.comet
        next == CASE todo = 0 -> "record"
                  [] s.local = s.comet -> IF s.finalized = 0 THEN "replace" ELSE "execute"
                  [] s.local = s.block /\ s.response = s.block -> "state"
    IN s' = [s EXCEPT !.phase = next, !.replay = todo]
Refresh ==
    \* The worker can lag the newly adopted checkpoint through Commit.
    /\ s.local = s.comet /\ s.checkpoint = 127 /\ s.finalized = 1
    /\ s' = [s EXCEPT !.phase = "land", !.trust = s.checkpoint]
LandNext ==
    /\ s.trust = 127
    /\ s.comet = s.block /\ s.block = s.local
    /\ s.floor <= 128 /\ 128 <= s.local
    /\ s' = [s EXCEPT !.phase = "decide", !.trust = 128, !.replay = 0,
                      !.latest = 128, !.finalized = 2, !.polls = 0,
                      !.finals = 0, !.commits = 0, !.ack = 0]

Observation ==
    Input \o <<Step,s.block,s.comet,s.response,s.local,s.replay,s.finals,s.commits,s.ack,
        Code(Signing(mode,s.comet+1)),Code(Signing(mode,s.comet+2)),s.last,
        Mask(s.seen),Mask(s.confirmed),s.proposer,Mask(s.pv),Mask(s.pc),
        s.disk,s.local,s.pending,s.el,s.checkpoint,s.floor,s.trust,Code(Signing(mode,s.disk+2)),
        s.tip,s.latest,s.finalized,s.polls,s.accepted>>
Next ==
    /\ Step < 4 /\ UNCHANGED <<mode,who,stop,sibling>>
    /\ IF s.phase = "record"
       THEN /\ rows' = Append(rows,Observation)
            /\ s' = [s EXCEPT !.phase = <<"reopen","handshake","refresh","done">>[Step+1]]
            /\ Exporting \/ \E log \in Logs :
                 Len(rows') <= Len(log) /\ rows' = SubSeq(log,1,Len(rows'))
       ELSE /\ UNCHANGED rows
            /\ CASE s.phase = "decide" -> Decide
                 [] s.phase = "execute" -> Execute
                 [] s.phase = "result" -> SaveResult
                 [] s.phase = "save" -> SaveApp
                 [] s.phase = "prune" -> Prune
                 [] s.phase = "commit" -> Commit
                 [] s.phase = "ack" -> Reply
                 [] s.phase = "state" -> SaveState
                 [] s.phase = "reopen" -> Reopen
                 [] s.phase = "read" -> Authenticate
                 [] s.phase = "handshake" -> Handshake
                 [] s.phase = "replace" -> WaitForSibling
                 [] s.phase = "wait" -> WaitForFinality
                 [] s.phase = "refresh" -> Refresh
                 [] s.phase = "land" -> LandNext

\* Compare the four externally sampled boundaries to a table of
\* complete operations. In a resumed application 131 can be durable
\* even though the interrupted process never returned from Commit.
AtSample ==
    LET live == Step \in {0,3}
        h == IF Step = 3 THEN 132 ELSE 131
        pc == Votes(h)
        behind == sibling # 0 /\ Step < 2
        actor == IF h = 131 THEN <<1,4,4,2,4>>[mode+1] ELSE <<2,2,4,4,4>>[mode+1]
        real == Bit(stop < 3)
        calls == CASE Step = 0 -> <<0,Bit(stop > 0),Bit(stop > 3),Bit(stop > 4)>>
                   [] Step = 1 -> <<0,0,0,0>>
                   [] Step = 2 -> <<Bit(stop < 6),real,real,real>>
                   [] OTHER -> <<0,1,1,1>>
    IN /\ s.proposer = IF live THEN actor ELSE 0
       /\ s.pv = IF live THEN pc ELSE {}
       /\ s.pc = s.pv /\ s.block = h
       /\ <<s.replay,s.finals,s.commits,s.ack>> = calls
       /\ s.comet = IF Step < 2 /\ stop < 6 THEN 130 ELSE h
       /\ s.response = IF Step < 2 /\ stop < 2 THEN 130 ELSE h
       /\ s.disk = IF Step < 2 /\ stop < 3 THEN 130 ELSE h
       /\ s.local = IF Step = 0 /\ stop = 3 THEN 130 ELSE s.disk
       /\ s.pending = IF Step = 0 /\ stop \in 1..3 THEN 131 ELSE 0
       /\ s.el = IF Step < 2 /\ stop = 0 THEN 130 ELSE h
       /\ s.floor = IF Step < 3 /\ stop = 3 THEN 126 ELSE s.checkpoint
       /\ s.tip = IF behind THEN sibling ELSE 0
       /\ s.latest = IF behind /\ sibling = 1 THEN 126 ELSE h - 4
       /\ s.finalized = IF behind THEN 0 ELSE h - 130
       /\ s.polls = IF Step = 2 /\ sibling # 0 THEN 2 ELSE 0
       /\ s.accepted = Bit(live /\ ~behind)
       /\ s.trust = IF sibling # 0 /\ Step < 3 THEN 126 ELSE h - 4
StoreOrder ==
    LET last == IF who \in Votes(131) THEN s.block ELSE IF mode \in {1,2} THEN 128 ELSE 129
    IN /\ s.block \in 130..132 /\ s.cur.bounded /\ s.cur.power = Signing(mode,s.block)
       /\ s.last = last /\ s.seen = Votes(s.block) /\ s.confirmed = Votes(s.block-1)
       /\ s.comet <= s.local /\ s.local <= s.disk /\ s.disk <= s.response
       /\ s.response <= s.el /\ s.el <= s.block
       /\ s.pending # 0 => (s.pending = s.block /\ s.local < s.pending /\ s.el = s.pending)
       /\ s.checkpoint = s.disk - 4 /\ s.floor \in 126..s.checkpoint
       /\ s.phase = "read" => (s.trust = 0 /\ s.local = s.disk /\ s.pending = 0)
       /\ s.phase \in {"replace","wait"} =>
           (sibling # 0 /\ s.trust = 126 /\ s.finalized = 0 /\ s.pending = 0
            /\ s.disk = 130 /\ s.el = 130 /\ s.comet = 130 /\ s.block = 131
            /\ IF s.phase = "replace" THEN s.tip = sibling /\ s.polls = 0
               ELSE s.tip = 0 /\ s.latest = 127 /\ s.polls = 1)
       /\ s.phase = "execute" => (s.finalized = s.block - 130 /\ s.tip = 0)
       /\ s.phase = "land" => s.trust = 127
       /\ s.phase = "record" => AtSample
StoreSpec == Init /\ [][Next]_vars /\ WF_vars(Next)
StoreProgress ==
    /\ [][s'.comet >= s.comet /\ s'.disk >= s.disk /\ s'.floor >= s.floor
          /\ s'.last >= s.last /\ s'.finalized >= s.finalized]_vars
    /\ ((Exporting /\ rows = <<>>) ~> (Step = 4 /\ s.comet = 132 /\ s.floor = 128))
StoreReport ==
    IF Step = 4 /\ (Exporting \/ rows \in Logs)
    THEN PrintT("ETNA " \o ToString(rows)) ELSE TRUE
==========================================================================
