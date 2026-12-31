---------------------- MODULE RecoveryReturnTrace ----------------------
EXTENDS Naturals, Sequences, FiniteSets, TLC, TraceData

\* A has reopened at 8 while B, C and D have committed through 12.
\* Launch A when slot 3 is final. Only then take B offline. All L1 slots
\* are offsets from the initial finalized block in the two-slot fixture.
VARIABLES replace, phase, chain, readAt, app, target, trusted, online, starts, votes, rows
vars == <<replace,phase,chain,readAt,app,target,trusted,online,starts,votes,rows>>
A == 1
B == 2
Peers == 1..4
Keyed == starts # <<>> /\ starts[Len(starts)]
Voters == IF Keyed THEN online ELSE online \ {A}
Tip == 10 + Len(votes)
Step == Len(rows)
Latest == Len(chain)
Final == Latest - 2
seen == readAt = Final
First == IF Latest < 3 THEN 0 ELSE IF chain[3] = "X" THEN 1 ELSE 2
Landed(n) == {j \in 1..n : chain[j] \in {"X","retry9"}}
Receipt == IF Landed(Latest) = {} THEN 0 ELSE CHOOSE j \in Landed(Latest) : TRUE
Inbox(n) == IF \E j \in 1..n : chain[j] = "land10" THEN 10
            ELSE IF Landed(n) # {} THEN 9 ELSE 8
Pending == Inbox(Latest)
Checkpoint == Inbox(Final)
Bit(b) == IF b THEN 1 ELSE 0
Mask(s) == Bit(A \in s) + 2 * Bit(B \in s) + 4 * Bit(3 \in s) + 8 * Bit(4 \in s)

Init ==
    /\ replace \in {0,1}
    /\ Exporting \/ replace \in {log[1][1] : log \in Logs}
    /\ phase = "sample" /\ chain = <<"base","config9">> /\ readAt = 0
    /\ app = 8 /\ target = 8 /\ trusted = 8 /\ starts = <<>>
    /\ online = {2,3,4} /\ votes = <<online,online>> /\ rows = <<>>

\* X lands 9. Its sibling Y shares the same parent but carries no landing.
\* Rebuild the next block from the selected branch's latest Inbox.
Mine ==
    LET block == CASE Latest = 2 -> "X"
                   [] Latest = 3 /\ Pending = 8 -> "retry9"
                   [] Latest = 6 -> "config10"
                   [] Latest = 7 -> "land10"
                   [] OTHER -> "empty"
    IN /\ Latest < 10 /\ chain' = Append(chain,block)
       /\ phase' = "follow" /\ UNCHANGED readAt
       /\ UNCHANGED <<app,target,trusted,online,starts,votes,rows>>
Replace ==
    /\ Latest = 3 /\ Final < Latest /\ chain[Latest] = "X"
    /\ chain' = Append(SubSeq(chain,1,Latest-1),"Y")
    /\ phase' = "follow" /\ UNCHANGED readAt
    /\ UNCHANGED <<app,target,trusted,online,starts,votes,rows>>

\* Allow polling, deciding and applying to interleave. A can learn the
\* target while still behind it. Its local match requires a committed block.
Refresh ==
    /\ ~seen \/ (trusted = 0 /\ app >= target)
    /\ target' = Checkpoint /\ trusted' = IF app >= target' THEN target' ELSE 0
    /\ readAt' = Final /\ UNCHANGED <<phase,chain,app,online,starts,votes,rows>>
Decide ==
    /\ Tip < Checkpoint + 4 /\ 3 * Cardinality(Voters) > 2 * Cardinality(Peers)
    /\ votes' = Append(votes,Voters)
    /\ UNCHANGED <<phase,chain,readAt,app,target,trusted,online,starts,rows>>
Apply ==
    /\ A \in online /\ app < Tip /\ app' = app + 1
    /\ UNCHANGED <<phase,chain,readAt,target,trusted,online,starts,votes,rows>>
Launch ==
    /\ online' = online \cup {A} /\ starts' = <<trusted = target>>
    /\ phase' = "follow" /\ UNCHANGED <<chain,readAt,app,target,trusted,votes,rows>>
Promote ==
    /\ A \in online /\ ~Keyed /\ trusted = target
    /\ starts' = Append(starts,TRUE)
    /\ UNCHANGED <<phase,chain,readAt,app,target,trusted,online,votes,rows>>
Depart ==
    /\ online' = online \ {B} /\ phase' = "mine"
    /\ UNCHANGED <<chain,readAt,app,target,trusted,starts,votes,rows>>

\* Only a sample requires a read at the current finalized pin. Replacing X
\* leaves that pin intact. At slots 7..9 the next mine can race the worker.
Unsampled == Latest \in 7..9
Quiet ==
    /\ ~Unsampled /\ seen /\ Tip = Checkpoint + 4
    /\ A \in online => app = Tip /\ trusted = target /\ Keyed
    /\ phase' = "sample"
    /\ UNCHANGED <<chain,readAt,app,target,trusted,online,starts,votes,rows>>
Sample ==
    LET comet == IF A \in online THEN app ELSE 0
        route == IF Latest = 5 THEN Len(starts) ELSE 0
        row == <<replace,Step,Latest,Final,First,Receipt,Pending,Checkpoint,Tip,app,app-4,
                 target,trusted,comet,route,Tip-1,Mask(votes[Len(votes)-1])>>
    IN /\ rows' = Append(rows,row)
       /\ Exporting \/ \E log \in Logs :
             Len(rows') <= Len(log) /\ rows' = SubSeq(log,1,Len(rows'))
       /\ phase' = CASE Latest = 3 /\ replace = 1 /\ First = 1 -> "replace"
                     [] Latest = 5 -> IF A \in online THEN "depart" ELSE "launch"
                     [] Latest = 10 -> "done"
                     [] OTHER -> "mine"
       /\ UNCHANGED <<chain,readAt,app,target,trusted,online,starts,votes>>
Next ==
    /\ phase # "done" /\ UNCHANGED replace
    /\ CASE phase = "sample" -> Sample
         [] phase = "mine" -> Mine
         [] phase = "replace" -> Replace
         [] phase = "launch" -> Launch
         [] phase = "depart" -> Depart
         [] phase = "follow" -> Refresh \/ Decide \/ Apply \/ Promote \/ Quiet \/ (Unsampled /\ Mine)

\* Reference from the schedule alone. The successor of 13 carries B's vote
\* exactly when 9 became final before A rejoined.
Observation(k) ==
    LET n == IF k < 2 THEN k ELSE k-replace
        l == CASE n <= 2 -> n+2 [] n <= 4 -> 5 [] n = 5 -> 6 [] OTHER -> 10
        first == IF k = 0 THEN 0 ELSE IF k = 1 THEN 1 ELSE 1+replace
        pending == IF n = 6 THEN 10 ELSE IF k = 0 \/ (k = 2 /\ replace = 1) THEN 8 ELSE 9
        receipt == IF pending = 8 THEN 0 ELSE IF k = 1 THEN 3 ELSE 3+replace
        c == IF n = 6 THEN 10 ELSE IF l >= 5+replace THEN 9 ELSE 8
        h == IF n < 4 THEN 8 ELSE c+4
        route == IF n = 4 THEN 2-replace ELSE 0
        previous == IF n = 6 /\ replace = 1 THEN 13 ELSE 14
    IN <<replace,k,l,l-2,first,receipt,pending,c,c+4,h,h-4,c,IF h >= c THEN c ELSE 0,
         IF n < 4 THEN 0 ELSE h,route,c+3,previous>>
ReturnOrder ==
    /\ SubSeq(chain,1,2) = <<"base","config9">>
    /\ Latest >= 3 => chain[3] \in {"X","Y"}
    /\ Cardinality(Landed(Latest)) <= 1
    /\ Tip <= Checkpoint + 4 /\ app <= Tip
    /\ readAt \in 0..Final /\ target = Inbox(readAt)
    /\ phase = "sample" => seen
    /\ trusted > 0 => trusted = target /\ trusted <= app
    /\ Keyed => trusted > 0
    /\ phase = "depart" => Keyed /\ app = Tip
    /\ \A j \in DOMAIN votes :
          votes[j] = IF j <= 3-replace THEN {2,3,4} ELSE {1,3,4}
    /\ Step > 0 => rows[Step] = Observation(Step-1)
ReturnSpec == Init /\ [][Next]_vars /\ WF_vars(Next)
ReturnProgress ==
    /\ [][Final' >= Final /\ readAt' >= readAt /\ SubSeq(chain',1,Final) = SubSeq(chain,1,Final)
           /\ Checkpoint' >= Checkpoint /\ Tip' >= Tip /\ app' >= app]_vars
    /\ ((Exporting /\ rows = <<>>) ~> (phase = "done" /\ Step = 7+replace /\ Tip = 14))
ReturnReport ==
    IF phase = "done" /\ (Exporting \/ rows \in Logs)
    THEN PrintT("ETNA " \o ToString(rows)) ELSE TRUE
==========================================================================
