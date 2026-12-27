---------------------------- MODULE CatchUpSteps ----------------------------
EXTENDS AheadSteps
VARIABLES history, path, local

\* B already applied both original blocks. For each delivery A first
\* receives either a proposal or the deciding vote without the parts.
CommitFirst(h) == IF h = 43 THEN path \in {3,4} ELSE path \in {2,4}
Observation(event) ==
    LET h == IF event = 4 THEN Applied ELSE Applied + 1
        parentFlag == Flag(IF h = 43 THEN p.second ELSE f.precommits[h-1])
        checked == "A" \in f.votes[h]
        visible == checked \/ Applied = h
        signature == CASE f.afterDecision[h] = "block" -> 2
                        [] f.afterDecision[h] = "nil" -> 3
                        [] OTHER -> 0
    IN <<profile, route, path, event, h + 88, Applied + 88, PeerHeight, parentFlag,
         IF visible THEN children[h].flag ELSE 0, IF visible THEN children[h].miss ELSE 3,
         IF checked THEN 2 ELSE 0, signature, IF checked THEN 1 ELSE 0,
         IF Applied = h THEN Flag(f.precommits[h]) ELSE 0, children[h].seen>> \o StakeRow(local)

CatchUpStart ==
    /\ AheadStart /\ ahead = 2 /\ path \in 1..4
    /\ history = <<>> /\ local = Before
Ignore(event) == TRUE
Prefix ==
    /\ AheadStep(Ignore)
    \* Share the setup through 129 only. Even if B has released A,
    \* the local seat changes only when A applies the original block.
    /\ local' = IF ledger'.height <= 129 THEN ledger'
                ELSE IF Applied' = 42 THEN RosterPost(local,0) ELSE local
    /\ history' = IF Applied' = 42 THEN <<Observation(1)'>> ELSE history
Vote(event) == UNCHANGED local /\ history' = Append(history,Observation(event)')
Receive ==
    /\ Applied \in 42..43 /\ Next
    /\ UNCHANGED <<profile,route,ahead,ledger,children>>
    /\ LET h == Applied + 1 IN
       IF f.afterDecision[h] # "none" THEN
           /\ Apply /\ local' = RosterPost(local,children[h].miss)
           /\ history' = Append(history,Observation(4)') \o
                 (IF Applied' = 43 THEN <<Observation(1)'>> ELSE <<>>)
       ELSE IF CommitFirst(h) THEN CommitBeforeParts /\ Vote(3)
       ELSE IF "A" \notin f.votes[h] THEN Prevote("A") /\ Vote(2)
       ELSE Precommit("A") /\ Vote(3)

CatchUpStep ==
    /\ UNCHANGED path /\ IF Applied = 41 THEN Prefix ELSE Receive
LocalLedger ==
    /\ Applied = 41 =>
        /\ local.height = (IF ledger.height < 129 THEN ledger.height ELSE 129)
        /\ local.bond = InitialBond
    /\ Applied >= 42 => Decided = 44 /\ local.height = Applied + 88
    /\ Applied = 44 => local = ledger /\ f.blocks = chain
    /\ \A h \in 43..44 : Applied >= h =>
        /\ f.afterDecision[h] = (IF CommitFirst(h) THEN "nil" ELSE "block")
        /\ children[h].seen = 1 /\ children[h].flag = 1
=============================================================================
