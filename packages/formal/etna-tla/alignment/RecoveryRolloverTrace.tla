--------------------- MODULE RecoveryRolloverTrace ---------------------
EXTENDS Integers, FiniteSets, RosterPower, RecoveryRules, TLC, TraceData

\* RecoveryRoundsTrace and RecoveryFreshTrace supply the halted prefix,
\* the reopened heads and the record check. Their label 42 maps to the
\* common checkpoint at 126. Only this suffix uses absolute L2 heights.
VARIABLES old, branch, mode, cut, s, rows
vars == <<old,branch,mode,cut,s,rows>>
Input == <<old,branch,mode,cut>>
Peers == {"A","B","C"}
Bit(b) == IF b THEN 1 ELSE 0
Mask(v) == Bit("A" \in v) + 2*Bit("B" \in v) + 4*Bit("C" \in v)
Power(a,b,c) == [i \in Peers |-> CASE i = "A" -> a [] i = "B" -> b [] OTHER -> c]
Code(p) == p["A"] + 4*p["B"] + 16*p["C"]
Total(p) == p["A"] + p["B"] + p["C"]
Eligible(p) == {i \in Peers : p[i] > 0}
EnoughFor(p, v) == BlockQuorum(p["A"],p["B"],p["C"],v)
Zero == Power(0,0,0)
Fallback == Power(1,1,1)
BC == Power(0,1,2)
AC == Power(1,0,2)
\* At 126 the live seats have changed after the frozen snapshot was
\* taken. In G1 each occupied seat has one extra base unit of stake.
AtCut == CASE mode \in {0,3} -> Zero [] mode = 1 -> BC [] OTHER -> AC
Remainder(p) == Cardinality(Eligible(p))
MeetsMinimum(p) == Total(p) > 3 \/ (Total(p) = 3 /\ Remainder(p) >= 2)

\* The validator addresses of the three fixture keys break ties C, A, B.
\* Track round-zero priorities when updating NextValidators. The only
\* addition is B, at total power four before removals (floor(4/8) = 0).
\* The invariant below bounds the spread so rescaling is never required.
Tie == Power(2,3,1)
Advance(prev, p) ==
    LET keys == Eligible(p)
        added == keys \ Eligible(prev.power)
        total == Total(prev.power) + Cardinality(added)
        raw == [i \in Peers |-> IF i \notin keys THEN 0 ELSE
                    IF i \in added THEN -(total + (total \div 8)) ELSE prev.priority[i]]
        avg == Total(raw) \div Cardinality(keys)
        score == [i \in keys |-> raw[i] - avg + p[i]]
        lead == CHOOSE i \in keys : \A j \in keys :
                   score[i] > score[j] \/ (score[i] = score[j] /\ Tie[i] <= Tie[j])
    IN [power |-> p, proposer |-> Mask({lead}),
        priority |-> [i \in Peers |-> IF i \notin keys THEN 0 ELSE
                         score[i] - IF i = lead THEN Total(p) ELSE 0],
        bounded |-> \A i,j \in keys : raw[i] - raw[j] <= 2*Total(p)]
StartSet(p) == Advance([power |-> p, priority |-> Zero],p)
G0 == [generation |-> 0, start |-> 123, nonce |-> 0, tip |-> 126]
G1 == AdvanceGeneration(G0,G0.tip)
OldHeads == CASE branch = 0 -> {} [] branch = 1 -> {"B","C"} [] OTHER -> Peers
Outstanding == [i \in Peers |-> IF i \in OldHeads THEN Power(1,0,0) ELSE Power(1,1,2)]
Archive == <<Mask(OldHeads),Code(Outstanding["A"]),Code(Outstanding["B"]),
             Code(Outstanding["C"]),Bit(branch # 0)>>
Image(h,current,future,seen,app) ==
    [h |-> h, current |-> current, future |-> future, seen |-> seen, app |-> app]
Genesis ==
    LET first == StartSet(Fallback)
    IN Image(G1.start,first,Advance(first,Fallback),{},Fallback)
Cleared ==
    LET none == [power |-> Zero, proposer |-> 0, priority |-> Zero, bounded |-> TRUE]
    IN Image(0,none,none,{},Zero)
Boundary(p) == IF Cardinality(Eligible(p)) = 3 THEN {"A","B"} ELSE {"C"}
H == Len(rows) + 127
Init ==
    /\ old \in 0..1 /\ branch \in 0..2 /\ mode \in 0..4 /\ cut \in {0,126,127,128,129,130}
    /\ Exporting \/ Input \in {SubSeq(log[1],1,4) : log \in Logs}
    /\ rows = <<>>
    /\ s = [phase |-> "open", archive |-> Archive, disk |-> Genesis, live |-> Genesis,
            reopened |-> {}, restarted |-> FALSE, signers |-> Zero, proposer |-> 0,
            prepared |-> 0, processed |-> {}, votes |-> {}, commits |-> {},
            exactPV |-> {}, exactPC |-> {}, locked |-> FALSE, decided |-> FALSE,
            applied |-> {}, confirmed |-> {}, pending |-> Zero, source |-> 0,
            appNext |-> Zero, committed |-> {}, generation |-> 0,
            seats |-> AtCut, full |-> 124, stamp |-> 126, snapshot |-> Power(1,1,2)]

\* A cut is a single coordinated restart of three complete stores.
\* Rebuild from the durable image, including both future committees.
ResumeAt == IF s.disk.h = G1.start THEN "offer" ELSE "record"
BoundaryCut ==
    IF cut = s.disk.h
    THEN s' = [s EXCEPT !.phase = "restore", !.restarted = TRUE, !.live = Cleared]
    ELSE s' = [s EXCEPT !.phase = ResumeAt, !.restarted = FALSE]
Reopen ==
    /\ s.live = Cleared
    /\ s' = [s EXCEPT !.phase = ResumeAt, !.live = s.disk, !.reopened = Peers]
Propose ==
    LET cur == s.live.current
    IN /\ s.live.h + 1 = H
       /\ s' = [s EXCEPT !.phase = "partialPV", !.signers = cur.power,
                         !.proposer = cur.proposer, !.prepared = cur.proposer,
                         !.processed = Peers, !.confirmed = s.live.seen,
                         !.locked = FALSE, !.decided = FALSE, !.applied = {}, !.committed = {},
                         !.votes = {}, !.commits = {}, !.exactPV = {}, !.exactPC = {}]
PartialPrevote ==
    LET v == Boundary(s.signers)
    IN s' = [s EXCEPT !.phase = "fullPV", !.exactPV = v, !.votes = v,
                      !.locked = EnoughFor(s.signers,v)]
CompletePrevote ==
    LET v == Eligible(s.signers) \cap s.processed
    IN s' = [s EXCEPT !.phase = "partialPC", !.votes = v, !.locked = EnoughFor(s.signers,v)]
PartialPrecommit ==
    /\ s.locked
    /\ LET v == Boundary(s.signers)
       IN s' = [s EXCEPT !.phase = "fullPC", !.exactPC = v, !.commits = v,
                         !.decided = EnoughFor(s.signers,v)]
CompletePrecommit ==
    /\ s.locked
    /\ s' = [s EXCEPT !.phase = "apply", !.commits = s.votes,
                      !.decided = EnoughFor(s.signers,s.votes)]
Finalize ==
    /\ s.decided
    /\ LET due == s.generation # G1.generation \/ H \div 128 > s.full \div 128
           candidate == IF due THEN s.seats ELSE s.snapshot
           valid == MeetsMinimum(candidate)
           post == IF H = 127 /\ mode \in {3,4} THEN BC ELSE s.seats
       IN s' = [s EXCEPT !.phase = "commit", !.appNext = s.live.app,
                         !.stamp = H, !.full = IF due THEN H ELSE @,
                         !.generation = G1.generation, !.seats = post, !.snapshot = candidate,
                         !.pending = IF valid THEN candidate ELSE Fallback,
                         !.source = IF valid THEN 2 ELSE 1]
Commit ==
    LET prior == s.live.future
        next == Advance(prior,s.pending)
        saved == Image(H,prior,next,s.commits,s.pending)
    IN /\ s.decided /\ s.live.h + 1 = H
       /\ s' = [s EXCEPT !.phase = "open", !.applied = Peers, !.committed = Peers,
                         !.disk = saved, !.live = saved]
Observation ==
    Input \o s.archive \o
      <<H,s.proposer,Code(s.signers),Mask(s.votes),Mask(s.commits),Mask(s.applied),
        Code(s.live.current.power),Code(s.live.future.power),Mask(s.live.seen),
        Mask(s.confirmed),Bit(s.restarted),Mask(s.exactPV),Mask(s.exactPC),
        Mask(s.reopened),s.prepared,Mask(s.processed),Mask(s.committed),
        Code(s.appNext),Code(s.live.app),s.source,
        s.stamp,s.full,Total(s.snapshot),Remainder(s.snapshot)>>
Next ==
    /\ Len(rows) < 4 /\ UNCHANGED <<old,branch,mode,cut>>
    /\ IF s.phase = "record"
       THEN /\ rows' = Append(rows,Observation)
            /\ s' = [s EXCEPT !.phase = "offer"]
            /\ Exporting \/ \E log \in Logs :
                 Len(rows') <= Len(log) /\ rows' = SubSeq(log,1,Len(rows'))
       ELSE /\ UNCHANGED rows
            /\ CASE s.phase = "open" -> BoundaryCut
                 [] s.phase = "restore" -> Reopen
                 [] s.phase = "offer" -> Propose
                 [] s.phase = "partialPV" -> PartialPrevote
                 [] s.phase = "fullPV" -> CompletePrevote
                 [] s.phase = "partialPC" -> PartialPrecommit
                 [] s.phase = "fullPC" -> CompletePrecommit
                 [] s.phase = "apply" -> Finalize
                 [] s.phase = "commit" -> Commit

\* Read the expected signer schedule directly from the height where it
\* takes effect, independently of the two registers advanced at Commit.
At(h) ==
    CASE h < 129 \/ mode = 0 \/ (h = 129 /\ mode = 3) -> Fallback
      [] mode = 2 \/ (h = 129 /\ mode = 4) -> AC
      [] OTHER -> BC
Leader(h) ==
    CASE h = 127 -> 4 [] h = 128 -> 1
      [] h = 129 -> IF mode \in {2,4} THEN 4 ELSE 2
      [] OTHER -> IF mode = 2 THEN 1 ELSE 4
RolloverOrder ==
    LET d == s.disk
        all == Eligible(At(H))
        sample == IF At(H) = Fallback THEN {"A","B"} ELSE {"C"}
    IN /\ s.archive = Archive
       /\ d.h \in 126..130
       /\ IF s.phase = "restore" THEN s.live = Cleared /\ cut = d.h ELSE d = s.live
       /\ d.current.bounded /\ d.future.bounded
       /\ d.current.power = At(d.h+1) /\ d.future.power = At(d.h+2)
       /\ d.app = d.future.power
       /\ d.seen = IF d.h = 126 THEN {} ELSE Eligible(At(d.h))
       /\ s.phase = "fullPV" => (~s.locked /\ s.votes = sample)
       /\ s.phase = "fullPC" => (~s.decided /\ s.commits = sample)
       /\ s.phase = "commit" => (s.disk.h = H-1 /\ s.pending = At(H+2))
       /\ s.phase = "record" =>
             /\ d.h = H /\ s.signers = At(H) /\ s.proposer = Leader(H)
             /\ s.prepared = s.proposer /\ s.processed = Peers
             /\ s.exactPV = sample /\ s.exactPC = sample
             /\ s.votes = all /\ s.commits = all /\ s.locked /\ s.decided
             /\ s.applied = Peers /\ s.committed = Peers
             /\ s.confirmed = IF H = 127 THEN {} ELSE Eligible(At(H-1))
             /\ s.stamp = H /\ s.full = IF H = 127 THEN 127 ELSE 128
             /\ s.generation = 1
             /\ s.snapshot = IF At(H+2) = Fallback THEN Zero ELSE At(H+2)
             /\ s.appNext = At(H+1) /\ s.source = IF At(H+2) = Fallback THEN 1 ELSE 2
             /\ s.restarted = (cut = H)
             /\ s.reopened = IF cut \in 126..H THEN Peers ELSE {}
RolloverSpec == Init /\ [][Next]_vars /\ WF_vars(Next)
RolloverProgress ==
    /\ [][s'.archive = s.archive /\ s'.disk.h \in s.disk.h..(s.disk.h + 1)]_vars
    /\ ((Exporting /\ rows = <<>>) ~> (Len(rows) = 4 /\ s.disk.h = 130))
RolloverReport ==
    IF Len(rows) = 4 /\ (Exporting \/ rows \in Logs)
    THEN PrintT("ETNA " \o ToString(rows)) ELSE TRUE
==========================================================================
