-------------------------- MODULE SeatRaceTrace --------------------------
EXTENDS Bond, Sequences, TLC, TraceData
VARIABLES mode, post, history

\* Four equal fallback signers. A (4) is the only missing signer. Its
\* top-up competes with a new registration B (5) after automatic release.
Rule == [minimum |-> 1000, bps |-> 1000, every |-> 3, release |-> 3]
Release == IF mode <= 2 THEN 127 ELSE 128
Missing(h) == h \in (Release-2)..(Release+2)
Action(h) ==
    CASE h = Release -> IF mode \in {1,3} THEN 1 ELSE 2
      [] h = Release+1 -> 3
      [] OTHER -> 0
Initial == [s \in 0..3 |-> s+1]
Has(live,k) == \E s \in DOMAIN live : live[s] = k
Seat(live,k) == CHOOSE s \in DOMAIN live : live[s] = k
Word(live,k) == IF Has(live,k) THEN 1 + 256 * Seat(live,k) ELSE 0
Mask(live,h) == IF Missing(h) /\ Has(live,4) THEN 2^Seat(live,4) ELSE 0
Occupied(live) ==
    LET bit(s) == IF live[s] # 0 THEN 2^s ELSE 0
    IN bit(0) + bit(1) + bit(2) + bit(3)
Store(live,a,b) ==
    LET amount(k) == CASE k = 0 -> 0 [] k = 4 -> a [] k = 5 -> b [] OTHER -> 2000
    IN [members |-> live, total |-> amount(live[0]) + amount(live[1]) +
                                    amount(live[2]) + amount(live[3])]

\* Apply the same charge and full-store rule as the temporal model. The
\* seat is vacated before the store and the block's user transactions.
AfterCharge(live,bond) ==
    [s \in DOMAIN live |-> IF live[s] = 4 /\ ~bond.held THEN 0 ELSE live[s]]
Start(r,h) ==
    LET snapshot(bond) == Store(AfterCharge(r.live,bond),bond.eff,r.other)
        charged == ApplyBond(r,h,Mask(r.live,h) # 0,0,Rule,snapshot,FALSE)
    IN [charged EXCEPT !.live = AfterCharge(r.live,charged.bond)]

\* STAKE-4.1-14a. Failure returns the entire pre-call state, including
\* the principal and bond id. A and B have valid and pre-funded calls.
Claim(r,k) ==
    LET empty == {s \in DOMAIN r.live : r.live[s] = 0}
        first == CHOOSE s \in empty : \A t \in empty : s <= t
        funded == IF k = 4 THEN [r EXCEPT !.bond = Fund(@,200,Rule)]
                  ELSE [r EXCEPT !.other = 3000, !.issued = @+1]
    IN IF empty = {} THEN r ELSE [funded EXCEPT !.live[first] = k]
Transactions(r,action) ==
    CASE action \in {1,2} ->
           LET first == Claim(r,3+action)
           IN Claim(first,6-action)
      [] action = 3 ->
           LET exits == [r EXCEPT !.live[2] = 0, !.live[1] = 0]
           IN Claim(exits,IF r.bond.held THEN 5 ELSE 4)
      [] OTHER -> r
Sample(old,r,h) ==
    LET live == r.live
        saved == r.seats.members
        result == CASE Action(h) \in {1,2} -> live[3]-3
                    [] Action(h) = 3 -> live[1]-3 [] OTHER -> 0
        count(s) == IF live[s] = 4 THEN r.bond.count ELSE 0
    IN <<mode,h,IF Missing(h) THEN 1 ELSE 0,Action(h),Mask(old.live,h),result,
         Word(live,4),Word(live,5),count(1),count(3),r.bond.eff,r.other,
         r.issued,r.bond.paid,Occupied(live),r.height,r.full,r.seats.total,
         Word(saved,4),Word(saved,5)>>
TraceInit ==
    /\ mode \in 1..4 /\ history = <<>>
    /\ post = [height |-> 123, full |-> 123, seats |-> Store(Initial,2000,0),
               live |-> Initial, bond |-> Seated(2000), other |-> 0, issued |-> 4]
TraceNext ==
    /\ UNCHANGED mode /\ post.height < 132
    /\ LET h == post.height+1
       IN /\ post' = Transactions(Start(post,h),Action(h))
          /\ history' = Append(history,Sample(post,post',h))
          /\ Exporting \/ \E log \in Logs :
               Len(history') <= Len(log) /\ history' = SubSeq(log,1,Len(history'))
Accounting ==
    LET h == post.height
        aFirst == mode \in {1,3}
        waiting == h = Release /\ ~aFirst
        registered == h > Release \/ (h = Release /\ ~aFirst)
        expected == CASE h = Release-2 -> 1 [] h = Release-1 -> 2
                      [] h = Release+1 /\ aFirst -> 1
                      [] h = Release+2 -> IF aFirst THEN 2 ELSE 1
                      [] OTHER -> 0
    IN /\ post.bond.held = ~waiting /\ Has(post.live,4) = post.bond.held
       /\ post.bond.eff = IF waiting THEN 1800 ELSE 2000
       /\ post.bond.paid = IF h < Release THEN 0 ELSE 200
       /\ post.issued = IF registered THEN 5 ELSE 4
       /\ post.other = IF registered THEN 3000 ELSE 0
       /\ Has(post.live,5) = registered
       /\ post.live[3] = IF registered /\ ~aFirst THEN 5 ELSE 4
       /\ h > Release => post.live[1] = IF aFirst THEN 5 ELSE 4
       /\ Occupied(post.live) = IF h > Release THEN 11 ELSE 15
       /\ post.full = IF h < 128 THEN 123 ELSE 128
       /\ post.seats.total = IF h < 128 THEN 8000
                             ELSE CASE mode = 1 -> 8000 [] mode = 2 -> 9000 [] OTHER -> 6000
       /\ post.seats.members[3] = IF h < 128 THEN 4
                                  ELSE CASE mode = 1 -> 4 [] mode = 2 -> 5 [] OTHER -> 0
       /\ post.bond.count = expected
Report ==
    IF post.height = 132 /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history)) ELSE TRUE
=========================================================================
