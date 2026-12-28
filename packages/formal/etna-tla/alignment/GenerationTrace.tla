------------------------- MODULE GenerationTrace -------------------------
EXTENDS Bond, SignHistory, Sequences, TLC, TraceData
VARIABLES mode, post, history

\* Recover from checkpoint 126, 127 or 128. The first new block is
\* just before, at or just after the absolute store boundary.
Cut == IF mode = 4 THEN 127 ELSE 125 + mode
Rule == [minimum |-> 1000, bps |-> 1000, every |-> 3, release |-> 3]
OtherStake == 3 * 2500
Live(b) == IF b.held THEN OtherStake + b.eff ELSE OtherStake
Deposit(h) == CASE h = Cut -> 1000 [] h = Cut+1 -> 500 [] OTHER -> 0
Generation(h) == IF h > Cut THEN 1 ELSE 0

\* Precommits for the last two parents before the cut and the first
\* candidate block after recovery omit the tracked key. There is no
\* LastCommit in either generation's first block (CONS-3.4-7a).
MissingParent(t) == t \in {Cut-2, Cut-1, Cut+3}

\* Tags 1 and 2 distinguish two fallback lists with equal power.
\* In modes 2 and 4 the record at recovery names list 2, even though the
\* latest L1 block has list 1 again. A candidate is tagged by the
\* tracked key's power. Either fallback list shares one key with it.
Initial(g) == IF mode \in {2,4} /\ g = 1 THEN 2 ELSE 1
Minimum(g) == CASE g = 0 -> 7000 [] g = 1 /\ mode = 2 -> 10500
                   [] g = 1 /\ mode = 4 -> 10501 [] OTHER -> 7000

\* The launcher checks a fresh home before writing an owner record.
\* Codes match the restart traces. Only the first block has startup queries.
Gate(first, phase, head, last) ==
    IF ~first THEN 4 ELSE IF phase # "ready" THEN 0
    ELSE IF CanResumeAt(head,last,FALSE) THEN 1 ELSE 2

Advance(r,h) ==
    LET g == Generation(h)
        first == r.full = 0 \/ g # r.generation
        missed == ~first /\ MissingParent(h-1) /\ r.signing > 2
        next == ApplyBond(r,h,missed,Deposit(h),Rule,Live,g # r.generation)
        signing == IF first THEN Initial(g) ELSE r.following
        following == IF first THEN Initial(g) ELSE r.queued
        queued == IF next.seats >= Minimum(g) THEN (next.seats - OtherStake) \div 10 ELSE 1
        updates == IF following = queued THEN 0 ELSE IF queued = 1 THEN 2
                   ELSE IF following \in {1,2} THEN 5 ELSE 1
        \* The current anchor always names list 1. ProcessProposal
        \* prefetches it. Cold execution needs it only on fallback.
        kept == IF first THEN Initial(g) ELSE r.cold
        both == IF kept = 1 THEN 1 ELSE 3
        \* Key 2 is present in all three sets. After committing the old
        \* checkpoint it also prevotes at h+1 without applying that block.
        last == r.signed[g]
        written == IF h = Cut THEN h+1 ELSE h
    IN [next EXCEPT !.generation = g, !.bitmap = IF missed THEN 8 ELSE 0,
                    !.parentPower = IF first THEN 0 ELSE r.signing,
                    !.signing = signing, !.following = following,
                    !.queued = queued, !.updates = updates,
                    !.warm = both, !.cold = IF queued = 1 THEN both ELSE kept,
                    !.waiting = Gate(first,"acquiring",r.height,last),
                    !.catching = Gate(first,"catching_up",r.height,last),
                    !.ready = Gate(first,"ready",r.height,last),
                    !.before = last, !.signed[g] = written]
Sample(r) ==
    <<mode,r.height,r.generation,r.bitmap,Deposit(r.height),r.bond.count,
      r.bond.eff,IF r.bond.held THEN 1 ELSE 0,r.height,r.full,r.seats,
      r.bond.paid,IF r.bond.held THEN 769 ELSE 0,
      r.signing,r.following,r.queued,r.updates,r.warm,r.cold,Minimum(r.generation),
      r.waiting,r.catching,r.ready,r.before,r.signed[r.generation],
      IF r.generation = 0 THEN 0 ELSE r.signed[0]>>
TraceInit ==
    /\ mode \in 1..4
    /\ post = [height |-> 120, full |-> 0, seats |-> 0, bond |-> Seated(2000),
               generation |-> 0, bitmap |-> 0, parentPower |-> 0, signing |-> 0, following |-> 0,
               queued |-> 0, updates |-> 0, warm |-> 0, cold |-> 0,
               waiting |-> 4, catching |-> 4, ready |-> 4, before |-> 0,
               signed |-> [g \in 0..1 |-> 0]]
    /\ history = <<>>
TraceNext ==
    /\ UNCHANGED mode /\ post.height < 132
    /\ post' = Advance(post,post.height+1)
    /\ history' = Append(history,Sample(post'))
    /\ Exporting \/ \E log \in Logs :
         Len(history') <= Len(log) /\ history' = SubSeq(log,1,Len(history'))

\* The power of a missing key is its weight in the parent set.
Quorum ==
    IF post.bitmap = 0 THEN TRUE
    ELSE /\ post.parentPower > 2
         /\ 3 * post.parentPower < OtherStake \div 10 + post.parentPower
Accounting ==
    LET h == post.height
        first == Cut + 1
        full == IF h < 128 THEN (IF h = first THEN first ELSE 121)
                ELSE IF first = 129 /\ h >= 129 THEN 129 ELSE 128
        power(t) == IF t < first THEN 200
                    ELSE IF first = 127 /\ t >= 128 THEN 350 ELSE 300
        start == IF h < first THEN 121 ELSE first
        pair == IF start = 128 THEN 2 ELSE 1
        below == mode = 4 /\ h >= first
        active(t) == IF below THEN 1 ELSE power(t)
    IN h > 120 =>
       /\ post.bond.held /\ post.bond.paid = 0
       /\ post.bond.count = CASE h = Cut -> 2 [] h \in {Cut-1, Cut+4} /\ ~below -> 1
                                  [] OTHER -> 0
       /\ post.bond.eff = IF h < Cut THEN 2000 ELSE IF h = Cut THEN 3000 ELSE 3500
       /\ post.full = full
       /\ post.seats = IF h < first THEN 9500 ELSE 7500 + 10 * power(h)
       /\ post.signing = IF h < start+2 THEN pair ELSE active(h-2)
       /\ post.following = IF h = start THEN pair ELSE active(h-1)
       /\ post.queued = active(h)
       /\ post.cold = (IF below THEN 3 ELSE pair)
       /\ post.warm = IF pair = 2 THEN 3 ELSE 1
       /\ post.updates = CASE h = start -> IF below THEN 2 ELSE 5
                             [] h = 128 /\ first = 127 -> 1 [] OTHER -> 0
FileHistory ==
    LET h == post.height
        start == h \in {121,Cut+1}
    IN h > 120 =>
       /\ post.waiting = IF start THEN 0 ELSE 4
       /\ post.catching = IF start THEN 0 ELSE 4
       /\ post.ready = IF start THEN 1 ELSE 4
       /\ post.before = IF start THEN 0 ELSE h-1
       /\ post.signed[0] = IF h < Cut THEN h ELSE Cut+1
       /\ post.signed[1] = IF h <= Cut THEN 0 ELSE h
       \* At the same ready head, the old file would need its owner.
       /\ h = Cut+1 => Gate(TRUE,"ready",Cut,post.signed[0]) = 2
Report ==
    IF post.height = 132 /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history)) ELSE TRUE
=========================================================================
