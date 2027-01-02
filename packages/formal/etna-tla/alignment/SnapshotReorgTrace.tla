----------------------- MODULE SnapshotReorgTrace -----------------------
EXTENDS ReorgTrace
VARIABLES depthB, late, split, read, scans
scanVars == <<forkVars,depthB,late,split,read,scans>>
ScanInput == ReorgInput \o <<depthB,late,split>>
\* Each attempt reads the number, hash, config, checkpoint, landing,
\* generation and limit. 5 denotes no checkpoint in this 0,2,4 fixture.
EmptyScan == [count |-> 0, number |-> 0, pin |-> 0, seen |-> 5]
ScanInit ==
    /\ ReorgInit /\ route = 2 /\ branch \in 0..1
    /\ depthB \in {1,3} /\ late \in 0..1 /\ split \in 0..7
    /\ late = 1 => branch = 1 /\ depth = 1 /\ depthB = 3
    /\ Exporting \/ ScanInput \in {SubSeq(log[1],1,7) : log \in Logs}
    /\ read = EmptyScan /\ scans = <<>>

\* 1 identifies A, 2 the B head, 3 a lower block on B. A number is
\* resolved on the branch selected at the time of the second request.
HeightNow == IF head = 1 THEN depth ELSE depthB
Resolve(n) == CASE n > HeightNow -> 0 [] n < HeightNow -> 3 [] OTHER -> head
ScanTip(id) ==
    LET image == CASE id = 1 -> archived
                   [] id = 3 /\ late = 1 -> common
                   [] OTHER -> sibling
    IN image.cut.included.height-40
\* Selecting B after the last view cannot invalidate a completed response.
Query ==
    /\ Len(forkRows) >= 3 /\ Len(scans) < 2 /\ (head = 2 \/ (Len(scans) = 0 /\ read.count < split))
    /\ UNCHANGED forkVars
    /\ LET i == read.count + 1
           n == IF i = 1 THEN HeightNow ELSE read.number
           id == IF i = 2 THEN Resolve(n) ELSE read.pin
           status == CASE i = 2 /\ id = 0 -> 2
                       [] i > 2 /\ id = 1 /\ head = 2 -> 3
                       [] OTHER -> 1
           seen == IF i = 4 /\ status = 1 THEN ScanTip(id) ELSE read.seen
       IN IF i = 7 \/ status # 1
          THEN /\ read' = EmptyScan
               /\ scans' = Append(scans, ScanInput \o
                     <<Len(scans)+1,i,n,id,seen,status,IF status = 1 THEN seen ELSE 5>>)
          ELSE /\ read' = [count |-> i, number |-> n, pin |-> id, seen |-> seen]
               /\ UNCHANGED scans

ScanAction ==
    \/ /\ ImportA \/ ExecuteB
       /\ UNCHANGED <<read,scans>>
    \/ /\ SelectB
       /\ (read.count = split \/ (split = 7 /\ Len(scans) = 1))
       /\ UNCHANGED <<read,scans>>
    \/ Query
ScanNext ==
    /\ UNCHANGED <<branch,depthB,late,split>> /\ ScanAction
    /\ Exporting \/ scans' = scans \/ \E log \in Logs :
          Len(scans') <= Len(log) /\ scans' = SubSeq(log,1,Len(scans'))

ExpectedScan(k) ==
    LET after == IF k = 1 THEN split ELSE 0
        short == after = 1 /\ depthB < depth
        past == after = 1 /\ depthB > depth
        lost == after \in 2..6
        tip == IF branch = 0 \/ (past /\ late = 1) THEN prefix ELSE 4
    IN ScanInput \o <<k,IF short THEN 2 ELSE IF lost THEN after+1 ELSE 7,
        IF after = 0 THEN depthB ELSE depth,
        CASE short -> 0 [] past -> 3 [] after >= 2 -> 1 [] OTHER -> 2,
        CASE short \/ (lost /\ after < 4) -> 5 [] after >= 4 -> 4 [] OTHER -> tip,
        IF short THEN 2 ELSE IF lost THEN 3 ELSE 1,
        IF short \/ lost THEN 5 ELSE IF after = 7 THEN 4 ELSE tip>>
ScanOrder ==
    /\ \A k \in DOMAIN scans : scans[k] = ExpectedScan(k)
    /\ Len(scans) = 2 => head = 2 /\ scans[2][14] = Frontier-40
ScanSpec == ScanInit /\ [][ScanNext]_scanVars /\ WF_scanVars(ScanNext)
ScanProgress ==
    /\ AHistory!Order /\ BHistory!Order /\ [][CheckpointOrder]_vars
    /\ ((Exporting /\ phase = "fill") ~> (Len(scans) = 2))
ScanReport ==
    IF Len(scans) = 2 /\ (Exporting \/ scans \in Logs)
    THEN PrintT("ETNA " \o ToString(scans)) ELSE TRUE
==========================================================================
