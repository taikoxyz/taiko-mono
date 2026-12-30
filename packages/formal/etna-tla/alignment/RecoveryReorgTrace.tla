------------------------ MODULE RecoveryReorgTrace ------------------------
EXTENDS RecoveryRules, Sequences, TLC, TraceData

\* Both branches start at an already finalized L2 landing, at 0 or 2.
\* Each symbol is one L1 block. L is the known successful landing to 4
\* from PeerPoolTrace. K replaces the fallback list, I cancels nonce 0.
\* R has the original cut and nonce, C the new cut, N the new nonce.
\* J sets a third list. X executes R then J in the same block.
Plans == <<"---", "--R", "R--", "LR-", "LRC", "IRN", "RRN", "IR-", "RK-", "K-R",
          "KX-", "KXK", "KXN", "KRJ">>
VARIABLES prefix, old, new, a, b, selected, depth, rows
vars == <<prefix,old,new,a,b,selected,depth,rows>>
Input == <<prefix,old,new>>
Initial ==
    [tip |-> prefix, generation |-> 0, nonce |-> 0, start |-> 0, live |-> 1,
     records |-> <<[start |-> 0, block |-> 0, keys |-> 1]>>, receipt |-> 0]
Record(s) == s.records[s.generation+1]
Init ==
    /\ prefix \in {0,2} /\ old \in {0,2,9} /\ new \in 0..13
    /\ Exporting \/ Input \in {SubSeq(log[1],1,3) : log \in Logs}
    /\ a = <<Initial>> /\ b = <<Initial>>
    /\ selected = 1 /\ depth = 0 /\ rows = <<>>

\* RecoveryRules is shared with Settlement. An unsuccessful call
\* consumes a transaction but does not write a generation or a nonce.
Recover(s, op, at) ==
    LET cut == IF op = "C" THEN 4 ELSE prefix
        auth == IF op = "N" THEN 1 ELSE 0
        result == RecoveryResult(s.tip,cut,s.nonce,auth,FALSE)
        entry == [start |-> s.tip, block |-> at, keys |-> s.live]
    IN IF result = "recovered"
       THEN [AdvanceGeneration(s,s.tip) EXCEPT !.records = Append(@,entry), !.receipt = 1]
       ELSE [s EXCEPT !.receipt = 2]
Apply(s, op, at) ==
    CASE op = "-" -> [s EXCEPT !.receipt = 0]
      [] op = "L" -> [s EXCEPT !.tip = 4, !.receipt = 1]
      [] op = "K" -> [s EXCEPT !.live = 2, !.receipt = 1]
      [] op = "J" -> [s EXCEPT !.live = 3, !.receipt = 1]
      [] op = "X" -> [Recover(s,"R",at) EXCEPT !.live = 3]
      [] op = "I" -> [CancelNonce(s) EXCEPT !.receipt = 1]
      [] OTHER -> Recover(s,op,at)
Build(chain, path) ==
    LET i == Len(chain)
    IN /\ i <= 3
       /\ chain' = Append(chain, Apply(chain[i],SubSeq(Plans[path+1],i,i),i))

\* Selecting a sibling cannot move the finalized point. Finality can
\* advance only after selection and one observation at the previous pin.
BuildBranches ==
    /\ UNCHANGED <<selected,depth,rows>>
    /\ \/ Build(a,old) /\ UNCHANGED b
       \/ Build(b,new) /\ UNCHANGED a
Select ==
    /\ selected = 1 /\ Len(rows) = 1 /\ selected' = 2
    /\ UNCHANGED <<a,b,depth,rows>>
Finalize ==
    /\ selected = 2 /\ depth < 3 /\ Len(rows) = depth + 2
    /\ depth' = depth + 1 /\ UNCHANGED <<a,b,selected,rows>>
\* A second worker uses the captured generation-zero decisions to 4.
\* If A already recovered, restart that worker after the switch.
\* Otherwise return the pending proof on B, then poll after any rebuild.
OldJob(h) ==
    IF depth > 0 THEN 0
    ELSE IF selected = 1 THEN IF h.generation = 0 THEN 1 ELSE 2
    ELSE IF a[4].generation = 0
         THEN CASE h.generation # 0 -> 4 [] h.tip = 4 -> 5 [] OTHER -> 3
         ELSE CASE h.generation # 0 -> 2 [] h.tip = 4 -> 6 [] OTHER -> 7
\* Read the list at the finalized block when its hash still matches.
\* If the end of R also differs, the reader needs the earlier event.
Lookup(fin) ==
    LET r == Record(fin)
    IN IF r.keys = fin.live THEN 1
       ELSE IF b[r.block+1].live = r.keys THEN 2 ELSE 3
Observe ==
    /\ Len(a) = 4 /\ Len(b) = 4 /\ Len(rows) + 1 = selected + depth
    /\ LET latest == IF selected = 1 THEN a[4] ELSE b[4]
           fin == b[depth+1]
           \* A fresh lander compares latest with Comet on the finalized
           \* generation. 1 means another poll and 2 a terminal mismatch.
           runner == IF latest.generation = fin.generation THEN 1 ELSE 2
       IN rows' = Append(rows,Input \o
             <<Len(rows)+1,latest.tip,latest.generation,latest.nonce,
               Record(latest).block,Record(latest).keys,depth,fin.tip,
               fin.generation,fin.nonce,fin.live,Record(fin).start,
               Record(fin).block,Record(fin).keys,fin.receipt,runner,Lookup(fin),OldJob(latest)>>)
    /\ UNCHANGED <<a,b,selected,depth>>
Next ==
    /\ UNCHANGED <<prefix,old,new>>
    /\ BuildBranches \/ Select \/ Finalize \/ Observe
    /\ Exporting \/ rows' = rows \/ \E log \in Logs :
          Len(rows') <= Len(log) /\ rows' = SubSeq(log,1,Len(rows'))

\* Independent, closed-form expectations at depth d. Check every
\* intermediate block, including the failed middle call in plans 3..7.
Facts(path,d) ==
    LET tip == IF d > 0 /\ path \in {3,4} THEN 4 ELSE prefix
        early == d > 0 /\ path \in {2,6,8}
        mid == d >= 2 /\ path \in 10..13
        late == d = 3 /\ path \in {1,4,5,6,9,12}
        g == (IF early \/ mid THEN 1 ELSE 0) + (IF late THEN 1 ELSE 0)
        n == g + (IF d > 0 /\ path \in {5,7} THEN 1 ELSE 0)
    IN [tip |-> tip, generation |-> g, nonce |-> n,
        live |-> CASE path = 11 /\ d = 3 -> 2
                   [] mid /\ (path # 13 \/ d = 3) -> 3
                   [] (path = 8 /\ d >= 2) \/ (path >= 9 /\ d > 0) -> 2
                   [] OTHER -> 1,
        start |-> IF g = 0 THEN 0 ELSE tip,
        block |-> CASE late -> 3 [] mid -> 2 [] early -> 1 [] OTHER -> 0,
        keys |-> CASE path = 12 /\ late -> 3
                   [] mid \/ (path = 9 /\ late) -> 2 [] OTHER -> 1,
        receipt |-> CASE d = 1 /\ path >= 2 -> 1 [] d = 2 /\ path \in 3..7 -> 2
                      [] d = 2 /\ (path = 8 \/ mid) -> 1
                      [] late \/ (d = 3 /\ path >= 11) -> 1 [] OTHER -> 0]
Valid(chain,path) ==
    \A i \in DOMAIN chain :
        LET s == chain[i]
            f == Facts(path,i-1)
        IN /\ <<s.tip,s.generation,s.nonce,s.live,s.start,s.receipt>> =
              <<f.tip,f.generation,f.nonce,f.live,f.start,f.receipt>>
           /\ Len(s.records) = 1 + s.generation
           /\ Record(s) = [start |-> f.start, block |-> f.block, keys |-> f.keys]
           /\ i > 1 => SubSeq(s.records,1,Len(chain[i-1].records)) = chain[i-1].records
Expected(i) ==
    LET h == Facts(IF i = 1 THEN old ELSE new,3)
        d == IF i <= 2 THEN 0 ELSE i-2
        f == Facts(new,d)
        lookup == CASE new \in 10..12 /\ d = 2 -> 3
                     [] new = 10 /\ d = 3 -> 3
                     [] f.live # f.keys -> 2
                     [] OTHER -> 1
        job == CASE i > 2 -> 0
                 [] i = 1 -> IF old = 0 THEN 1 ELSE 2
                 [] new \in {0,7} -> IF old = 0 THEN 3 ELSE 7
                 [] new = 3 -> IF old = 0 THEN 5 ELSE 6
                 [] OTHER -> IF old = 0 THEN 4 ELSE 2
    IN Input \o <<i,h.tip,h.generation,h.nonce,h.block,h.keys,d,f.tip,
                  f.generation,f.nonce,f.live,f.start,f.block,f.keys,f.receipt,
                  IF h.generation = f.generation THEN 1 ELSE 2,lookup,job>>
ForkOrder ==
    /\ Valid(a,old) /\ Valid(b,new)
    /\ depth > 0 => selected = 2
    /\ \A i \in DOMAIN rows : rows[i] = Expected(i)
RecoverySpec == Init /\ [][Next]_vars /\ WF_vars(Next)
RecoveryProgress ==
    /\ [][selected' >= selected /\ depth' >= depth /\ depth' <= depth+1]_vars
    /\ ((Exporting /\ rows = <<>>) ~> (Len(rows) = 5))
Report ==
    IF Len(rows) = 5 /\ (Exporting \/ rows \in Logs)
    THEN PrintT("ETNA " \o ToString(rows)) ELSE TRUE
=========================================================================
