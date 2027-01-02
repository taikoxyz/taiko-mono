---------------------------- MODULE BondTrace ----------------------------
EXTENDS Bond, Sequences, TLC, TraceData
VARIABLES mode, post, history

\* Unit projection of the same ApplyBond used by MissRelease and
\* MissReturn. Supply the system call's bit directly. All amounts are
\* token base units and the single seated bond occupies seat zero.
Unit == 1000000000
Rule ==
    [minimum |-> Unit, bps |-> 1000, every |-> IF mode = 8 THEN 3600 ELSE 3,
     release |-> CASE mode = 8 -> 10800 [] mode = 5 -> 6 [] OTHER -> 7]
InitialStake ==
    CASE mode \in {3,6} -> Unit + 1 [] mode = 4 -> 1111111112 [] OTHER -> 2 * Unit
Single(bond) ==
    IF bond.held THEN [total |-> bond.eff, power |-> bond.eff \div Unit]
    ELSE [total |-> 0, power |-> 0]
Miss(h) ==
    CASE mode = 1 -> h <= 128
      [] mode = 2 -> h \notin {124,128}
      [] mode \in {3,4,6} -> h >= 126
      [] mode = 5 -> h \in 123..129
      [] mode = 7 -> h >= 125
      [] mode = 8 -> h <= 10921
Deposit(h) ==
    CASE mode \in {1,5,6} /\ h = 129 -> 1
      [] mode = 3 /\ h = 128 -> 100000000
      [] mode = 6 /\ h = 128 -> 99999999
      [] mode = 7 /\ h = 128 -> 200000000
      [] OTHER -> 0
Last == IF mode = 8 THEN 11008 ELSE 130
Observed(h) ==
    mode # 8 \/ h \in {122,3720,3721,3722,3839,3840,7320,7321,7322,7423,7424,
                        10920,10921,10922,11007,11008}
Sample(h,r) ==
    <<mode,h,IF Miss(h) THEN 1 ELSE 0,Deposit(h),r.bond.count,
      IF r.bond.held THEN 1 ELSE 0,r.bond.eff,r.bond.paid,
      r.height,r.full,r.seats.total,r.seats.power>>
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit ==
    /\ mode \in 1..8 /\ history = <<>>
    /\ LET bond == Seated(InitialStake)
       IN post = [height |-> 121, full |-> 121, seats |-> Single(bond), bond |-> bond]
TraceNext ==
    /\ UNCHANGED mode /\ post.height < Last
    /\ LET h == post.height + 1
       IN /\ post' = ApplyBond(post,h,Miss(h),Deposit(h),Rule,Single,FALSE)
          /\ IF Observed(h) THEN history' = Append(history,Sample(h,post')) /\ Compatible'
             ELSE UNCHANGED history
\* The uninterrupted run starts with two units at 121. Its three
\* 10% charges leave 1.8, 1.62 and 1.458 units. The third also frees
\* the seat. A full store sees the balance before any user top-up.
LongBalance(h) ==
    CASE h < 3721 -> 2000000000 [] h < 7321 -> 1800000000
      [] h < 10921 -> 1620000000 [] OTHER -> 1458000000
StoredStake(h) ==
    CASE h < 128 -> InitialStake
      [] mode = 8 -> IF h < 10921 THEN LongBalance(h) ELSE 0
      [] mode \in {2,7} -> 1800000000
      [] mode = 4 -> Unit
      [] OTHER -> 0
Accounting ==
    LET h == post.height
        added == (IF h >= 128 THEN Deposit(128) ELSE 0) + (IF h >= 129 THEN Deposit(129) ELSE 0)
    IN /\ post.full = IF h < 128 THEN 121 ELSE (h \div 128) * 128
       /\ post.seats.total = StoredStake(post.full)
       /\ post.seats.power = post.seats.total \div Unit
       /\ mode = 8 =>
            /\ post.bond.eff = LongBalance(h)
            /\ post.bond.count = IF h < 10921 THEN h-121 ELSE 0
            /\ post.bond.held = (h < 10921)
       /\ (mode \in {3,4,6} /\ h >= 128) =>
            post.bond.paid = IF mode = 4 THEN 111111112 ELSE 100000001
       \* An input row covers the interval ending at its sample. Compression
       \* must preserve each bit and every top-up inside that interval.
       /\ (h > 121 /\ ~Observed(h)) => (Miss(h) = Miss(h+1) /\ Deposit(h) = 0)
       /\ post.bond.eff = InitialStake - post.bond.paid + added
       /\ post.bond.count < Rule.release
       /\ post.bond.held => post.bond.eff >= Unit
       /\ ~post.bond.held => post.bond.count = 0
Report ==
    IF post.height = Last /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history)) ELSE TRUE
==========================================================================
