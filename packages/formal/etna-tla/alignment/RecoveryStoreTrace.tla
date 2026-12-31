----------------------- MODULE RecoveryStoreTrace -----------------------
EXTENDS RecoveryCommittee, TLC, TraceData

\* Keep the three peers and the round-zero turnover schedule. Two
\* peers commit first. Sample the remaining peer, including FilePV if
\* that key has since left the set. Its block store is ahead of its
\* state store from SaveBlock until the state save after the ABCI reply.
VARIABLES mode, who, stop, s, rows
vars == <<mode,who,stop,s,rows>>
Input == <<mode,Mask({who}),stop>>
Step == Len(rows)
Votes(h) == Eligible(Signing(mode,h))
OldVote == IF who \in Votes(130) THEN 130 ELSE IF who \in Votes(129) THEN 129 ELSE 128
Init ==
    /\ mode \in 0..4 /\ who \in Peers /\ stop \in 0..6
    /\ Exporting \/ Input \in {SubSeq(log[1],1,3) : log \in Logs}
    /\ rows = <<>>
    /\ s = [phase |-> "decide", block |-> 130, comet |-> 130, response |-> 130,
            disk |-> 130, local |-> 130, pending |-> 0, el |-> 130,
            checkpoint |-> 126, floor |-> 126, trust |-> 127,
            cur |-> BeforeLimit(mode), last |-> OldVote,
            seen |-> Votes(130), confirmed |-> Votes(129), proposer |-> 0,
            pv |-> {}, pc |-> {}, replay |-> 0, finals |-> 0, commits |-> 0, ack |-> 0]

\* A stop only affects the first application. On restart the same
\* block may have to pass through these actions a second time.
After(k,phase) == IF Step = 0 /\ stop = k THEN "record" ELSE phase
Decide ==
    LET h == s.block + 1
        cur == Advance(s.cur,Signing(mode,h))
        votes == Eligible(cur.power)
    IN /\ s.comet = s.block /\ s.block = s.local
       /\ h <= s.trust + 4 /\ EnoughFor(cur.power,votes)
       /\ s' = [s EXCEPT !.phase = After(0,"execute"), !.block = h,
                         !.cur = cur, !.proposer = cur.proposer,
                         !.last = IF who \in votes THEN h ELSE @,
                         !.pv = votes, !.pc = votes, !.seen = votes, !.confirmed = s.seen]
Execute ==
    /\ s.pending = 0 /\ s.local + 1 = s.block
    /\ s' = [s EXCEPT !.phase = After(1,"result"), !.el = s.block,
                      !.pending = s.block, !.finals = @ + 1]
SaveResult ==
    /\ s.pending = s.block
    /\ s' = [s EXCEPT !.phase = After(2,"save"), !.response = s.block]
SaveApp ==
    /\ s.pending = s.response
    /\ s' = [s EXCEPT !.phase = After(3,"prune"), !.disk = s.pending,
                      !.checkpoint = s.trust]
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
                      !.proposer = 0, !.pv = {}, !.pc = {}]
Authenticate ==
    /\ s.floor <= 127 /\ 127 <= s.local
    /\ s' = [s EXCEPT !.phase = "record", !.trust = 127]
Handshake ==
    \* Stock Comet's three cases. A saved response alone cannot stand
    \* in for Commit if the app still answers Info at the parent.
    LET todo == s.block - s.comet
        next == CASE todo = 0 -> "record"
                  [] s.local = s.comet -> "execute"
                  [] s.local = s.block /\ s.response = s.block -> "state"
    IN s' = [s EXCEPT !.phase = next, !.replay = todo]
LandNext ==
    /\ s.comet = s.block /\ s.block = s.local
    /\ s.floor <= 128 /\ 128 <= s.local
    /\ s' = [s EXCEPT !.phase = "decide", !.trust = 128, !.replay = 0,
                      !.finals = 0, !.commits = 0, !.ack = 0]

Observation ==
    Input \o <<Step,s.block,s.comet,s.response,s.local,s.replay,s.finals,s.commits,s.ack,
        Code(Signing(mode,s.comet+1)),Code(Signing(mode,s.comet+2)),s.last,
        Mask(s.seen),Mask(s.confirmed),s.proposer,Mask(s.pv),Mask(s.pc),
        s.disk,s.local,s.pending,s.el,s.checkpoint,s.floor,s.trust,Code(Signing(mode,s.disk+2))>>
Next ==
    /\ Step < 4 /\ UNCHANGED <<mode,who,stop>>
    /\ IF s.phase = "record"
       THEN /\ rows' = Append(rows,Observation)
            /\ s' = [s EXCEPT !.phase = <<"reopen","handshake","land","done">>[Step+1]]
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
                 [] s.phase = "land" -> LandNext

\* Compare the four externally sampled boundaries to a table of
\* complete operations. In a resumed application 131 can be durable
\* even though the interrupted process never returned from Commit.
AtSample ==
    LET live == Step \in {0,3}
        h == IF Step = 3 THEN 132 ELSE 131
        pc == Votes(h)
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
       /\ s.trust = h - 4
StoreOrder ==
    LET last == IF who \in Votes(131) THEN s.block ELSE IF mode \in {1,2} THEN 128 ELSE 129
    IN /\ s.block \in 130..132 /\ s.cur.bounded /\ s.cur.power = Signing(mode,s.block)
       /\ s.last = last /\ s.seen = Votes(s.block) /\ s.confirmed = Votes(s.block-1)
       /\ s.comet <= s.local /\ s.local <= s.disk /\ s.disk <= s.response
       /\ s.response <= s.el /\ s.el <= s.block
       /\ s.pending # 0 => (s.pending = s.block /\ s.local < s.pending /\ s.el = s.pending)
       /\ s.checkpoint = s.disk - 4 /\ s.floor \in 126..s.checkpoint
       /\ s.phase = "read" => (s.trust = 0 /\ s.local = s.disk /\ s.pending = 0)
       /\ s.phase = "record" => AtSample
StoreSpec == Init /\ [][Next]_vars /\ WF_vars(Next)
StoreProgress ==
    /\ [][s'.comet >= s.comet /\ s'.disk >= s.disk /\ s'.floor >= s.floor /\ s'.last >= s.last]_vars
    /\ ((Exporting /\ rows = <<>>) ~> (Step = 4 /\ s.comet = 132 /\ s.floor = 128))
StoreReport ==
    IF Step = 4 /\ (Exporting \/ rows \in Logs)
    THEN PrintT("ETNA " \o ToString(rows)) ELSE TRUE
==========================================================================
