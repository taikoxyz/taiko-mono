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
Image(h,current,future,seen,app,checkpoint) ==
    [h |-> h, current |-> current, future |-> future, seen |-> seen,
     app |-> app, checkpoint |-> checkpoint]
\* The ABCI state file can be one height ahead of the last common
\* restart image (disk) while the app handles Commit.
Stored(h,app,checkpoint) == [h |-> h, app |-> app, checkpoint |-> checkpoint]
Genesis ==
    LET first == StartSet(Fallback)
    IN Image(G1.start,first,Advance(first,Fallback),{},Fallback,G1.start)
Cleared ==
    LET none == [power |-> Zero, proposer |-> 0, priority |-> Zero, bounded |-> TRUE]
    IN Image(0,none,none,{},Zero,0)
Boundary(p) == IF Cardinality(Eligible(p)) = 3 THEN {"A","B"} ELSE {"C"}
H == Len(rows) + 127
Limit == 4
Landing == G1.start + 1
Init ==
    /\ old \in 0..1 /\ branch \in 0..2 /\ mode \in 0..4 /\ cut \in {0,126,127,128,129,130,131}
    /\ Exporting \/ Input \in {SubSeq(log[1],1,4) : log \in Logs}
    /\ rows = <<>>
    /\ s = [phase |-> "open", archive |-> Archive, disk |-> Genesis, live |-> Genesis,
            stored |-> Stored(G1.start,Fallback,G1.start),
            reopened |-> {}, rechecked |-> 0, restarted |-> FALSE, signers |-> Zero, proposer |-> 0,
            prepared |-> 0, processed |-> {}, votes |-> {}, commits |-> {},
            exactPV |-> {}, exactPC |-> {}, locked |-> FALSE, decided |-> FALSE,
            applied |-> {}, confirmed |-> {}, pending |-> Zero, source |-> 0,
            appNext |-> Zero, committed |-> {}, generation |-> 0,
            included |-> {}, blocked |-> 0, finalized |-> G1.start, matched |-> {},
            floor |-> G1.start, anchor |-> G1.start,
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
    /\ s' = [s EXCEPT !.phase = "recheck", !.live = s.disk]
Recheck ==
    \* Reopening a complete file is not enough to regain trust. Read
    \* the latest finalized record, including after the floor has moved.
    /\ s.floor <= s.finalized /\ s.finalized <= s.live.h
    /\ s' = [s EXCEPT !.phase = ResumeAt, !.reopened = Peers, !.rechecked = s.finalized]

\* CONS-3.3-4 and CONS-3.4-6. Model only the checkpoint height of
\* the anchor. Both witnesses before the landing prove checkpoint 126.
Anchor == IF H <= s.live.checkpoint + Limit THEN s.live.checkpoint ELSE s.finalized
Include ==
    /\ s.disk.h = G1.start + Limit
    /\ s' = [s EXCEPT !.phase = "probe", !.included = Peers]
Probe ==
    \* One unsigned PrepareProposal. No round or block has advanced.
    LET ready == H <= Anchor + Limit
    IN s' = [s EXCEPT !.phase = "finality", !.blocked = IF ready THEN 0 ELSE s.live.current.proposer]
FinalizeLanding ==
    /\ s.included = Peers
    /\ s' = [s EXCEPT !.phase = "read", !.finalized = Landing]
ReadLanding ==
    \* Schedule all three matching reads before the signed proposal.
    /\ s.floor <= s.finalized /\ s.finalized <= s.disk.h
    /\ s' = [s EXCEPT !.phase = "offer", !.matched = Peers]
Propose ==
    LET cur == s.live.current
    IN /\ s.live.h + 1 = H
       /\ H <= Anchor + Limit
       /\ s' = [s EXCEPT !.phase = "partialPV", !.signers = cur.power, !.anchor = Anchor,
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
       IN s' = [s EXCEPT !.phase = "save", !.appNext = s.live.app,
                         !.stamp = H, !.full = IF due THEN H ELSE @,
                         !.generation = G1.generation, !.seats = post, !.snapshot = candidate,
                         !.pending = IF valid THEN candidate ELSE Fallback,
                         !.source = IF valid THEN 2 ELSE 1]
SaveApp ==
    /\ s.decided /\ s.live.h + 1 = H
    /\ s' = [s EXCEPT !.phase = IF s.anchor > s.floor THEN "prune" ELSE "commit",
                      !.stored = Stored(H,s.pending,s.anchor)]
Prune ==
    \* The successful path deletes older app files before the ABCI reply.
    s' = [s EXCEPT !.phase = "commit", !.floor = s.stored.checkpoint]
Commit ==
    \* Observe both stores together after the reply and Comet state save.
    LET prior == s.live.future
        next == Advance(prior,s.pending)
        saved == Image(H,prior,next,s.commits,s.stored.app,s.stored.checkpoint)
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
        s.stamp,s.full,Total(s.snapshot),Remainder(s.snapshot),
        Mask(s.included),s.blocked,Mask(s.matched),s.disk.checkpoint,s.floor,s.rechecked>>
Next ==
    /\ Len(rows) < 5 /\ UNCHANGED <<old,branch,mode,cut>>
    /\ IF s.phase = "record"
       THEN /\ rows' = Append(rows,Observation)
            /\ s' = [s EXCEPT !.phase = IF H = 130 THEN "include" ELSE "offer"]
            /\ Exporting \/ \E log \in Logs :
                 Len(rows') <= Len(log) /\ rows' = SubSeq(log,1,Len(rows'))
       ELSE /\ UNCHANGED rows
            /\ CASE s.phase = "open" -> BoundaryCut
                 [] s.phase = "restore" -> Reopen
                 [] s.phase = "recheck" -> Recheck
                 [] s.phase = "include" -> Include
                 [] s.phase = "probe" -> Probe
                 [] s.phase = "finality" -> FinalizeLanding
                 [] s.phase = "read" -> ReadLanding
                 [] s.phase = "offer" -> Propose
                 [] s.phase = "partialPV" -> PartialPrevote
                 [] s.phase = "fullPV" -> CompletePrevote
                 [] s.phase = "partialPC" -> PartialPrecommit
                 [] s.phase = "fullPC" -> CompletePrecommit
                 [] s.phase = "apply" -> Finalize
                 [] s.phase = "save" -> SaveApp
                 [] s.phase = "prune" -> Prune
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
      [] h = 130 -> IF mode = 2 THEN 1 ELSE 4
      [] OTHER -> CASE mode = 0 -> 1 [] mode = 3 -> 2 [] OTHER -> 4
RolloverOrder ==
    LET d == s.disk
        all == Eligible(At(H))
        sample == IF At(H) = Fallback THEN {"A","B"} ELSE {"C"}
    IN /\ s.archive = Archive
       /\ d.h \in 126..131
       /\ d.checkpoint = IF d.h = 131 THEN 127 ELSE 126
       /\ d.h <= d.checkpoint + Limit
       /\ IF s.phase \in {"prune","commit"}
          THEN /\ d.h = H-1 /\ s.committed = {} /\ s.applied = {}
               /\ s.stored = Stored(H,At(H+2),IF H = 131 THEN 127 ELSE 126)
          ELSE s.stored = Stored(d.h,d.app,d.checkpoint)
       /\ s.phase = "prune" => s.stored.checkpoint > d.checkpoint
       /\ s.floor = IF s.phase = "prune" THEN d.checkpoint ELSE s.stored.checkpoint
       /\ s.phase \in {"probe","finality","read"} =>
             /\ d.h = 130 /\ s.included = Peers /\ s.matched = {}
             /\ s.finalized = IF s.phase = "read" THEN 127 ELSE 126
             /\ s.blocked = IF s.phase = "probe" THEN 0 ELSE Leader(131)
       /\ s.phase = "partialPV" /\ H = 131 =>
             /\ s.included = Peers /\ s.matched = Peers /\ s.finalized = 127
             /\ s.blocked = s.proposer /\ d.checkpoint = 126 /\ s.anchor = 127
       /\ IF s.phase = "restore" THEN s.live = Cleared /\ cut = d.h ELSE d = s.live
       /\ s.phase = "recheck" => (cut = d.h /\ s.reopened = {} /\ s.rechecked = 0)
       /\ s.rechecked = IF s.reopened = {} THEN 0 ELSE IF cut = 131 THEN 127 ELSE 126
       /\ d.current.bounded /\ d.future.bounded
       /\ d.current.power = At(d.h+1) /\ d.future.power = At(d.h+2)
       /\ d.app = d.future.power
       /\ d.seen = IF d.h = 126 THEN {} ELSE Eligible(At(d.h))
       /\ s.phase = "fullPV" => (~s.locked /\ s.votes = sample)
       /\ s.phase = "fullPC" => (~s.decided /\ s.commits = sample)
       /\ s.phase = "save" => (d.h = H-1 /\ s.pending = At(H+2))
       /\ s.phase = "record" =>
             /\ d.h = H /\ s.signers = At(H) /\ s.proposer = Leader(H)
             /\ s.prepared = s.proposer /\ s.processed = Peers
             /\ s.exactPV = sample /\ s.exactPC = sample
             /\ s.votes = all /\ s.commits = all /\ s.locked /\ s.decided
             /\ s.applied = Peers /\ s.committed = Peers
             /\ s.confirmed = IF H = 127 THEN {} ELSE Eligible(At(H-1))
             /\ s.finalized = d.checkpoint
             /\ s.included = IF H = 131 THEN Peers ELSE {}
             /\ s.matched = s.included
             /\ s.blocked = IF H = 131 THEN s.proposer ELSE 0
             /\ s.stamp = H /\ s.full = IF H = 127 THEN 127 ELSE 128
             /\ s.generation = 1
             /\ s.snapshot = IF At(H+2) = Fallback THEN Zero ELSE At(H+2)
             /\ s.appNext = At(H+1) /\ s.source = IF At(H+2) = Fallback THEN 1 ELSE 2
             /\ s.restarted = (cut = H)
             /\ s.reopened = IF cut \in 126..H THEN Peers ELSE {}
RolloverSpec == Init /\ [][Next]_vars /\ WF_vars(Next)
RolloverProgress ==
    /\ [][s'.archive = s.archive /\ s'.disk.h \in s.disk.h..(s.disk.h + 1)]_vars
    /\ ((Exporting /\ rows = <<>>) ~> (Len(rows) = 5 /\ s.disk.h = 131))
RolloverReport ==
    IF Len(rows) = 5 /\ (Exporting \/ rows \in Logs)
    THEN PrintT("ETNA " \o ToString(rows)) ELSE TRUE
==========================================================================
