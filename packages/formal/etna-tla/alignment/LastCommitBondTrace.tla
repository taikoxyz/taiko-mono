---------------------- MODULE LastCommitBondTrace ----------------------
EXTENDS SuccessorSteps, Bond, TLC, TraceData
VARIABLES policy, post, history

\* Consume Y's child's actual header bit. Each policy starts from a
\* separate one-bond ledger. Never feed the result back to consensus.
Amount == IF policy = 4 THEN 1000000000 ELSE 1500000000
Policy ==
    [minimum |-> 1000000000, bps |-> 1000,
     every |-> IF policy = 1 THEN 3600 ELSE 1,
     release |-> IF policy = 3 THEN 1 ELSE 10800]
Candidate(bond) ==
    IF bond.held THEN [total |-> bond.eff, weight |-> bond.eff \div 1000000000]
    ELSE [total |-> 0, weight |-> 0]
Row(bit,r) ==
    LET word == IF r.bond.held THEN 1 ELSE 0
    IN <<policy,cfg.b42,route,delivery,r.height,bit,r.bond.count,word,
         r.bond.eff,r.bond.paid,word,r.height,r.full,r.seats.total,r.seats.weight>>
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))

TraceInit ==
    /\ SuccessorStart /\ policy \in 1..4 /\ history = <<>>
    /\ post = [bond |-> Seated(Amount), height |-> 41, full |-> 0,
               seats |-> [total |-> 0, weight |-> 0]]
ApplyHeader(h,bit) ==
    /\ h = post.height + 1 /\ bit \in 0..1
    /\ post' = ApplyBond(post,h,bit = 1,0,Policy,Candidate,FALSE)
    /\ IF h \in {42,43,44,127,128}
       THEN history' = Append(history,Row(bit,post')) /\ Compatible'
       ELSE UNCHANGED history
OnSuccessor(event) ==
    \* A signed the parent at 41. The flag carried in 43 comes from
    \* B's proposal, even if A saved a different set of signatures.
    IF event = 1 THEN ApplyHeader(42,0)
    ELSE IF event = 8 THEN ApplyHeader(43,MissBit)
    ELSE UNCHANGED <<post,history>>
TraceNext ==
    /\ UNCHANGED policy
    /\ IF Applied < 43 THEN SuccessorStep(OnSuccessor)
       ELSE /\ UNCHANGED SuccessorVars /\ post.height < 128
            /\ ApplyHeader(post.height + 1,0)

Accounting ==
    /\ post.height = Applied \/ (Applied = 43 /\ post.height > 43)
    /\ post.bond.eff + post.bond.paid = Amount
    /\ post.bond.held => post.bond.eff >= Policy.minimum
    /\ post.bond.count > 0 => post.bond.held /\ post.height = 43
    /\ post.height \in 42..127 => post.full = 42 /\ post.seats.total = Amount
    /\ post.height = 128 => post.full = 128 /\ post.seats = Candidate(post.bond)
Report ==
    IF post.height = 128 /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history)) ELSE TRUE
========================================================================
