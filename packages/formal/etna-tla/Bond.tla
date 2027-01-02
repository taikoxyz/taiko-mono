------------------------------- MODULE Bond -------------------------------
EXTENDS Naturals

\* STAKE-4.2-5/6/6a. Follow one bond. paid is the cumulative transfer to
\* the slash sink. The fixtures have a free seat for every funded retake.
Seated(amount) == [eff |-> amount, held |-> TRUE, count |-> 0, paid |-> 0]
\* Decompose the product to keep TLC's bounded integers in range even
\* for the base-unit contract examples. Only the remainder rounds up.
Deduction(amount,bps) ==
    (amount \div 10000) * bps + ((amount % 10000) * bps + 9999) \div 10000
Charge(bond, bit, rule) ==
    LET n == IF bond.held /\ bit THEN bond.count + 1 ELSE 0
        fee == IF n > 0 /\ n % rule.every = 0
               THEN Deduction(bond.eff, rule.bps) ELSE 0
        left == bond.eff - fee
        keep == bond.held /\ n < rule.release /\ left >= rule.minimum
    IN [eff |-> left, held |-> keep, count |-> IF keep THEN n ELSE 0,
        paid |-> bond.paid + fee]
Fund(bond, amount, rule) ==
    [bond EXCEPT !.eff = @ + amount,
                 !.held = @ \/ (amount > 0 /\ bond.eff + amount >= rule.minimum)]

\* STAKE-4.2-7a. The first store of a generation does not move the
\* absolute 128-block boundary. A missed boundary remains due.
WriteSeats(old, h, live, changedGeneration) ==
    IF old.full = 0 \/ changedGeneration \/ h \div 128 > old.full \div 128
    THEN [old EXCEPT !.height = h, !.full = h, !.seats = live]
    ELSE [old EXCEPT !.height = h]

\* The system call takes its full store after charging the parent.
\* A positive top-up is a transaction in the new block.
ApplyBond(old,h,bit,deposit,rule,Candidate(_),changedGeneration) ==
    LET charged == Charge(old.bond,bit,rule)
        stored == WriteSeats(old,h,Candidate(charged),changedGeneration)
    IN [stored EXCEPT !.bond = Fund(charged,deposit,rule)]
==========================================================================
