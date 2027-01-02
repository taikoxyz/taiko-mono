-------------------- MODULE RecoveryRosterTrace --------------------
EXTENDS Naturals, FiniteSets, Sequences, TLC, TraceData

\* Four nodes run throughout. The first switch to AB is already active at 8.
\* The minimum stays at its maximum. Only the fallback list changes.
VARIABLES depth, phase, chain, receipts, checkpoint, tip, anchor, signing,
          active, queued, votes, voters, prior, rows
l1 == <<chain,receipts,checkpoint>>
committee == <<anchor,signing,active,queued>>
l2 == <<tip,committee,votes,voters,prior>>
vars == <<depth,phase,l1,l2,rows>>
AB == {1,2}
AC == {1,3}
CD == {3,4}
Pairs == {AB,AC,CD}
Flag(b) == IF b THEN 1 ELSE 0
Keys(s) == Flag(1 \in s) + 2*Flag(2 \in s) + 4*Flag(3 \in s) + 8*Flag(4 \in s)
Writes(s) == Flag("X" \in s) + 2*Flag("Y" \in s)
Latest == Len(chain)
Final == Latest-2
Included(h) == {tx \in {"X","Y"} : \E i \in 1..h : chain[i] = tx}
Roster(h) == IF "Y" \in Included(h) THEN CD ELSE IF "X" \in Included(h) THEN AC ELSE AB
Step == Len(rows)

Init ==
    /\ depth \in 0..2 /\ (Exporting \/ depth \in {s[1][1] : s \in Logs})
    /\ phase = "sample" /\ chain = <<"base","base">> /\ receipts = {}
    /\ checkpoint = 4 /\ tip = 8 /\ anchor = AB /\ signing = AB /\ active = AB
    /\ queued = AB /\ votes = {} /\ voters = AB /\ prior = {} /\ rows = <<>>

Write ==
    /\ LET tx == IF Latest = 2 THEN "X" ELSE "Y"
       IN /\ chain' = Append(chain,tx)
          /\ receipts' = receipts \cup {tx}
    /\ UNCHANGED <<checkpoint,l2>>
Replace ==
    /\ depth > 0 /\ Latest = 4 /\ Latest-depth >= Final
    /\ chain' = SubSeq(chain,1,Latest-depth) \o [i \in 1..depth |-> "empty"]
    /\ receipts' = IF depth = 1 THEN {"X"} ELSE {}
    /\ UNCHANGED <<checkpoint,l2>>
LandAt(h) ==
    /\ chain' = chain \o <<"verifier","land","next","next">>
    /\ checkpoint' = h /\ UNCHANGED <<receipts,l2>>
Land == LandAt(checkpoint+1)

\* Commit votes can arrive in either order. At a decision, the active
\* pair signs the new block and the newly anchored list is queued for H+2.
Vote ==
    /\ \E key \in active \ votes : votes' = votes \cup {key}
    /\ UNCHANGED <<phase,l1,tip,committee,voters,prior,rows>>
Decide ==
    /\ 3*Cardinality(votes) > 2*Cardinality(active)
    /\ tip' = tip+1 /\ prior' = voters /\ voters' = votes /\ votes' = {}
    /\ signing' = active /\ active' = queued /\ queued' = Roster(Final)
    /\ anchor' = Roster(Final) /\ phase' = "sample"
    /\ UNCHANGED <<l1,rows>>
Observe ==
    /\ rows' = Append(rows,<<depth,Step,Latest,Final,Writes(Included(Latest)),Writes(receipts),
                             Keys(Roster(Latest)),Keys(Roster(Final)),checkpoint,tip,Keys(anchor),
                             Keys(signing),Keys(active),Keys(queued),Keys(voters),Keys(prior),
                             Keys(queued \ active),Keys(active \ queued)>>)
    /\ phase' = CASE Latest < 4 -> "write"
                  [] Latest = 4 /\ depth > 0 /\ "Y" \in receipts -> "replace"
                  [] tip = 12 -> "done"
                  [] OTHER -> "land"
    /\ UNCHANGED <<l1,l2>>
Next ==
    /\ UNCHANGED depth
    /\ CASE phase = "sample" -> Observe
         [] phase = "vote" -> Vote \/ Decide
         [] phase = "write" -> Write /\ phase' = "sample" /\ UNCHANGED rows
         [] phase = "replace" -> Replace /\ phase' = "sample" /\ UNCHANGED rows
         [] phase = "land" -> Land /\ phase' = "vote" /\ UNCHANGED rows
         [] OTHER -> FALSE
    /\ Exporting \/ rows' = rows \/ \E log \in Logs :
         Len(rows') <= Len(log) /\ rows' = SubSeq(log,1,Len(rows'))

\* Reference by input and sample number. 3 = AB, 5 = AC, 12 = CD.
\* Swapping two members can preserve the voter count and total power.
Extra == Flag(depth > 0)
Survivor == CASE depth = 0 -> 12 [] depth = 1 -> 5 [] OTHER -> 3
Expected(k) ==
    LET hops == IF k <= 2+Extra THEN 0 ELSE k-2-Extra
        h == IF k < 2 THEN k+2 ELSE 4+4*hops
        keep == CASE k = 0 -> 0 [] k = 1 -> 1 [] k = 2 -> 3 [] OTHER -> <<3,1,0>>[depth+1]
        latest == CASE keep = 0 -> 3 [] keep = 1 -> 5 [] OTHER -> 12
        selected == IF hops = 0 THEN 3 ELSE Survivor
        current == IF hops >= 3 THEN Survivor ELSE 3
        last == CASE hops = 0 -> 0 [] hops = 4 -> Survivor [] OTHER -> 3
    IN <<depth,k,h,h-2,keep,keep,latest,selected,4+hops,8+hops,selected,current,
         IF hops >= 2 THEN Survivor ELSE 3,selected,current,last,
         IF hops = 1 THEN <<12,4,0>>[depth+1] ELSE 0,
         IF hops = 1 THEN <<3,2,0>>[depth+1] ELSE 0>>
RosterOrder ==
    /\ receipts = Included(Latest) /\ tip <= checkpoint+4
    /\ {anchor,signing,active,queued} \subseteq Pairs
    /\ votes \subseteq active /\ voters = signing /\ queued = anchor
    /\ Keys(anchor) = IF tip >= 9 THEN Survivor ELSE 3
    /\ Keys(active) = IF tip >= 10 THEN Survivor ELSE 3
    /\ Keys(signing) = IF tip >= 11 THEN Survivor ELSE 3
    /\ Step > 0 => rows[Step] = Expected(Step-1)
RosterSpec == Init /\ [][Next]_vars /\ WF_vars(Next)
RosterProgress ==
    /\ [][Final' >= Final /\ SubSeq(chain',1,Final) = SubSeq(chain,1,Final)
           /\ tip' >= tip /\ checkpoint' >= checkpoint]_vars
    /\ ((Exporting /\ Step = 0) ~> (phase = "done" /\ tip = 12 /\ Step = 7+Extra))
RosterReport ==
    IF phase = "done" /\ (Exporting \/ rows \in Logs)
    THEN PrintT("ETNA " \o ToString(rows)) ELSE TRUE
=============================================================================
