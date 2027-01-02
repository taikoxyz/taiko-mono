--------------------------- MODULE ForfeitTrace ---------------------------
EXTENDS Bond, Sequences, TLC, TraceData
VARIABLES mode, post, history

\* FORF-4.4-4..19. One issued bond, no withdrawal, and three other
\* seated bonds. Time advances two seconds per block. The owner calls an
\* authorized action after the system call in h. No L1 message is modeled.
TimeAt(h) == 1760000000 + 2*h
Rule == [minimum |-> 1000, bps |-> 1000, every |-> 3600, release |-> 10800]
First == CASE mode \in {45,50,52} -> 255 [] mode = 47 -> 257 [] OTHER -> 256
Action(h) ==
    CASE h \in First..(First+1) -> 1
      [] mode = 48 /\ h = 255 -> 2
      [] mode = 49 /\ h = 255 -> 3
      [] mode = 50 /\ h = 254 -> 4
      [] mode \in {51,52} /\ h = First - 1 -> 5
      [] OTHER -> 0
Stake(b) == 6000 + (IF b.held THEN b.eff ELSE 0)
Exit(r) ==
    [r EXCEPT !.exit = IF @ = 0 THEN r.height ELSE @,
              !.bond.held = FALSE, !.bond.count = 0]
Execute(r,a) ==
    LET deadline == IF a = 3 THEN TimeAt(254) ELSE TimeAt(257)
        fee == Deduction(r.bond.eff,1000)
    IN CASE a = 0 -> [r EXCEPT !.outcome = 0]
         [] a = 2 -> [Exit(r) EXCEPT !.outcome = 4]
         [] a = 4 -> [r EXCEPT !.outcome = 5]
         \* The failed payment rolls back only the owner's call.
         [] a = 5 -> [r EXCEPT !.outcome = 6]
         [] OTHER ->
            IF r.forfeited THEN [r EXCEPT !.outcome = 2]
            ELSE IF TimeAt(r.height) > deadline THEN [r EXCEPT !.outcome = 3]
            ELSE [Exit(r) EXCEPT !.forfeited = TRUE, !.outcome = 1,
                                !.bond.eff = @ - fee, !.bond.paid = @ + fee]

\* A four-member candidate clears 7000. With three members the client
\* chooses the fallback list. Tags 2000 and 0 denote the two complete sets.
Advance(h) ==
    LET a == Action(h)
        r == ApplyBond(post,h,FALSE,IF a = 4 THEN 500 ELSE 0,Rule,Stake,FALSE)
        queued == IF r.seats >= 7000 THEN 2000 ELSE 0
    IN [Execute(r,a) EXCEPT !.signing = post.following, !.following = post.queued,
                         !.queued = queued, !.updates = IF post.queued = queued THEN 0 ELSE 6]
Bit(b) == IF b THEN 1 ELSE 0
Sample(r) ==
    <<mode,r.height,Action(r.height),r.outcome,Bit(r.forfeited),r.exit,
      Bit(r.bond.held),r.bond.eff,r.bond.paid,IF r.bond.held THEN 769 ELSE 0,
      r.height,r.full,r.seats,r.signing,r.following,r.queued,r.updates>>

TraceInit ==
    /\ mode \in 45..52
    /\ post = [height |-> 253, full |-> 128, seats |-> 8000, bond |-> Seated(2000),
               exit |-> 0, forfeited |-> FALSE, outcome |-> 0, signing |-> 2000,
               following |-> 2000, queued |-> 2000, updates |-> 0]
    /\ history = <<>>
TraceNext ==
    /\ UNCHANGED mode /\ post.height < 386
    /\ post' = Advance(post.height+1)
    /\ history' = Append(history,Sample(post'))
    /\ Exporting \/ \E log \in Logs :
         Len(history') <= Len(log) /\ history' = SubSeq(log,1,Len(history'))

\* Independent deadlines for the live seat, stored membership and the
\* first affected signing height. Check every block, including both stores.
Accounting ==
    LET h == post.height
        released == IF mode = 48 THEN 255 ELSE First
        store == IF released < 256 THEN 256 ELSE 384
        amount == IF mode = 50 /\ h >= 254 THEN 2500 ELSE 2000
        result == CASE h = First -> 1
                    [] h = First + 1 -> 2
                    [] mode = 48 /\ h = 255 -> 4
                    [] mode = 49 /\ h = 255 -> 3
                    [] mode = 50 /\ h = 254 -> 5
                    [] mode = 51 /\ h = 255 -> 6
                    [] mode = 52 /\ h = 254 -> 6
                    [] OTHER -> 0
    IN /\ post.outcome = result
       /\ post.forfeited = (h >= First)
       /\ post.exit = IF h >= released THEN released ELSE 0
       /\ post.bond.held = (h < released)
       /\ post.bond.eff + post.bond.paid = amount
       /\ post.bond.paid = IF h >= First THEN amount \div 10 ELSE 0
       /\ post.full = 128 * (h \div 128)
       /\ post.seats = IF h < store THEN 8000 ELSE 6000
       /\ post.queued = IF h < store THEN 2000 ELSE 0
       /\ post.following = IF h < store + 1 THEN 2000 ELSE 0
       /\ post.signing = IF h < store + 2 THEN 2000 ELSE 0
       /\ post.updates = IF h = store THEN 6 ELSE 0
Report ==
    IF post.height = 386 /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history)) ELSE TRUE
============================================================================
