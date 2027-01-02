--------------------------- MODULE RosterSteps ---------------------------
EXTENDS LateInputs, Bond
VARIABLE profile

\* The switch is at 126. The first full store precedes registration
\* at 127. The full store at 128 selects A and B starting at 130.
\* Store totals in whole voting units to stay in TLC's integer range.
Unit == 1000000000
Terms == [minimum |-> Unit, bps |-> 1000,
          every |-> IF profile = 2 THEN 1 ELSE 3600, release |-> 10800]
InitialBond == Seated(Unit)
Candidate(bond) ==
    [A |-> IF bond.held THEN bond.eff \div Unit ELSE 0, B |-> cfg.b42]
Before ==
    [bond |-> InitialBond, height |-> 127, full |-> 127, seats |-> [A |-> 0, B |-> 0]]
RosterPost(r,miss) ==
    LET h == r.height + 1
        start == ApplyBond(r,h,miss # 0,0,Terms,Candidate,FALSE)
    IN IF h = 130 /\ profile = 3 THEN [start EXCEPT !.bond.held = FALSE] ELSE start

\* Profile 2 assigns A the second seat. In profile 3 A exits and C
\* fills the first seat in block 130. Only A can lack a commit.
SeatMask(r,flag) ==
    IF flag = 0 THEN 3
    ELSE IF flag = 2 \/ ~r.bond.held THEN 0
    ELSE IF profile = 2 THEN 2 ELSE 1

StakeRow(r) ==
    LET replaced == profile = 3 /\ r.height >= 130
        a == IF ~r.bond.held THEN 0 ELSE IF profile = 2 THEN 257 ELSE 1
        b == IF profile = 2 THEN 1 ELSE 257
    IN <<r.full,a,b,IF replaced THEN 1 ELSE 0,r.bond.eff,r.bond.count,0,0,
         r.bond.paid,IF replaced THEN 130 ELSE 0,r.height,r.seats.A + r.seats.B>>
=========================================================================
