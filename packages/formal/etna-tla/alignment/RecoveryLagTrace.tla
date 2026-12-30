------------------------ MODULE RecoveryLagTrace ------------------------
EXTENDS RecoveryReorgTrace

\* Both L1 sources select B. One has already finalized the recovery
\* at writer R. The second is still behind R when we open the saved
\* home and check a running app before its first successful refresh.
VARIABLES writer, behind, release, fixed, cursor, attempts
lagVars == <<vars,writer,behind,release,fixed,cursor,attempts>>
LagInput == Input \o <<writer,behind,release>>
LagInit ==
    /\ Init /\ old = 9 /\ new \in {1,2,4,6,10,12}
    /\ writer \in 1..3
    /\ Facts(new,writer).generation > Facts(new,writer-1).generation
    /\ behind \in 0..(writer-1) /\ release \in {writer,3}
    /\ Exporting \/ LagInput \in {SubSeq(log[1],1,6) : log \in Logs}
    /\ fixed = Initial /\ cursor = behind /\ attempts = <<>>

\* depth is the furthest finalized block on the two endpoints. Install
\* on the first and keep that store fixed while the second catches up.
Install ==
    /\ fixed.generation = 0 /\ depth = writer /\ Len(rows) = writer+2
    /\ fixed' = b[depth+1] /\ UNCHANGED <<vars,cursor,attempts>>
CatchUp ==
    /\ Len(attempts) = 2 /\ cursor < release /\ cursor < depth
    /\ cursor' = cursor+1 /\ UNCHANGED <<vars,fixed,attempts>>

\* RECOV-8-16. Before R a lower generation supplies no verdict. After
\* waiting twice, a single retry can see a generation newer than ours.
\* Only the running app persists a halt. Only a resumed home republishes.
Attempt ==
    /\ fixed.generation > 0 /\ Len(attempts) < 3
    /\ Len(attempts) = 2 => cursor = release
    /\ LET seen == b[cursor+1]
           waiting == seen.generation < fixed.generation /\ cursor < Record(fixed).block
           newer == seen.generation > fixed.generation
           live == IF waiting THEN 0 ELSE IF newer THEN 3 ELSE 1
           cold == IF newer THEN 3 ELSE IF seen.generation = fixed.generation THEN 1 ELSE 0
       IN attempts' = Append(attempts,LagInput \o
            <<Len(attempts)+1,fixed.generation,fixed.start,cursor,seen.generation,
              live,IF live = 1 THEN cursor ELSE 0,IF live = 3 THEN seen.generation ELSE 0,
              cold,IF cold = 1 THEN 1 ELSE 0>>)
    /\ UNCHANGED <<vars,fixed,cursor>>
LagAction ==
    \/ /\ \/ BuildBranches \/ Select \/ Observe
          \/ /\ depth < writer \/ fixed.generation > 0
             /\ Finalize
       /\ UNCHANGED <<fixed,cursor,attempts>>
    \/ Install
    \/ CatchUp
    \/ Attempt
LagNext ==
    /\ UNCHANGED <<prefix,old,new,writer,behind,release>> /\ LagAction
    /\ Exporting \/ attempts' = attempts \/ \E log \in Logs :
          Len(attempts') <= Len(log) /\ attempts' = SubSeq(log,1,Len(attempts'))

ExpectedLag(i) ==
    LET f == Facts(new,writer)
        d == IF i < 3 THEN behind ELSE release
        later == i = 3 /\ release = 3 /\ writer < 3 /\ new \in {6,12}
        verdict == IF i < 3 THEN 0 ELSE IF later THEN 3 ELSE 1
    IN LagInput \o <<i,f.generation,f.tip,d,Facts(new,d).generation,
         verdict,IF i = 3 /\ ~later THEN release ELSE 0,IF later THEN 2 ELSE 0,
         verdict,IF i = 3 /\ ~later THEN 1 ELSE 0>>
LagOrder ==
    /\ fixed.generation > 0 => fixed = b[writer+1] /\ Record(fixed).block = writer
    /\ Len(attempts) < 2 => cursor = behind
    /\ \A i \in DOMAIN attempts : attempts[i] = ExpectedLag(i)
LagSpec == LagInit /\ [][LagNext]_lagVars /\ WF_lagVars(LagNext)
LagProgress ==
    /\ [][cursor' >= cursor /\ depth' >= depth]_lagVars
    /\ ((Exporting /\ rows = <<>>) ~> (Len(attempts) = 3 /\ Len(rows) = 5))
LagReport ==
    IF Len(attempts) = 3 /\ Len(rows) = 5 /\ (Exporting \/ attempts \in Logs)
    THEN PrintT("ETNA " \o ToString(attempts)) ELSE TRUE
=========================================================================
