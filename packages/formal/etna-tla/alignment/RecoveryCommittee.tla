------------------------ MODULE RecoveryCommittee ------------------------
EXTENDS Integers, FiniteSets, RosterPower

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

\* The validator addresses of the three fixture keys break ties C, A, B.
\* Track round-zero priorities when updating NextValidators. The only
\* addition is B, at total power four before removals (floor(4/8) = 0).
\* The rollover invariant bounds the spread so rescaling is never required.
Tie == Power(2,3,1)
Ranked(prev, p, tie) ==
    LET keys == Eligible(p)
        added == keys \ Eligible(prev.power)
        total == Total(prev.power) + Cardinality(added)
        raw == [i \in Peers |-> IF i \notin keys THEN 0 ELSE
                    IF i \in added THEN -(total + (total \div 8)) ELSE prev.priority[i]]
        avg == Total(raw) \div Cardinality(keys)
        score == [i \in keys |-> raw[i] - avg + p[i]]
        lead == CHOOSE i \in keys : \A j \in keys :
                   score[i] > score[j] \/ (score[i] = score[j] /\ tie[i] <= tie[j])
    IN [power |-> p, proposer |-> Mask({lead}),
        priority |-> [i \in Peers |-> IF i \notin keys THEN 0 ELSE
                         score[i] - IF i = lead THEN Total(p) ELSE 0],
        bounded |-> \A i,j \in keys : raw[i] - raw[j] <= 2*Total(p)]
Advance(prev, p) == Ranked(prev,p,Tie)
StartSet(p) == Advance([power |-> p, priority |-> Zero],p)

Signing(mode,h) ==
    CASE h < 129 \/ mode = 0 \/ (h = 129 /\ mode = 3) -> Fallback
      [] mode = 2 \/ (h = 129 /\ mode = 4) -> AC
      [] OTHER -> BC

BeforeLimit(mode) ==
    LET h127 == StartSet(Fallback)
        h128 == Advance(h127,Fallback)
        h129 == Advance(h128,Signing(mode,129))
    IN Advance(h129,Signing(mode,130))
==========================================================================
