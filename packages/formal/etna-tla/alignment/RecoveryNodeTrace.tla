------------------------ MODULE RecoveryNodeTrace ------------------------
EXTENDS RecoveryReorgTrace

\* Keep a generation-zero App at committed height 0. Neither the first
\* three blocks of A nor any unfinalized block of B can advance its pin.
\* Poll once per second without competing requests. A missing finalized
\* header affects only the running worker at the switch (second 1).
VARIABLES delay, sec, worker, installed, samples
nodeVars == <<vars,delay,sec,worker,installed,samples>>
NodeInput == Input \o <<delay>>
Times == <<0,1,2,3,4,30,31>>
NodeInit ==
    /\ Init /\ delay \in 0..1
    /\ Exporting \/ NodeInput \in {SubSeq(log[1],1,4) : log \in Logs}
    /\ sec = 0 /\ installed = 0 /\ samples = <<>>
    /\ worker = [phase |-> 0, pin |-> 0, tip |-> 0, read |-> 0, evidence |-> 0, retry |-> 0]

\* 1 Ready, 2 CatchingUp, 3 permanently stopped. Preserve the last
\* target when stopping. Only a matched checkpoint arms the 30s pause.
Refresh(fin) ==
    IF worker.phase = 3 \/ sec < worker.retry THEN [worker EXCEPT !.read = 0]
    ELSE IF sec = 1 /\ delay = 1 THEN
        [worker EXCEPT !.read = 2, !.retry = IF worker.phase = 1 THEN sec + 30 ELSE 0]
    ELSE IF fin.generation > 0 THEN
        [worker EXCEPT !.phase = 3, !.read = 1, !.evidence = fin.generation]
    ELSE [worker EXCEPT !.phase = IF fin.tip = 0 THEN 1 ELSE 2,
                        !.pin = depth, !.tip = fin.tip, !.read = 1]

\* The offline home has the same old generation, but no durable halt.
\* On refusal a distinct empty home can install the retained checkpoint.
Poll ==
    /\ sec < 32 /\ sec' = sec + 1
    /\ IF sec < 5 THEN Observe ELSE UNCHANGED <<a,b,selected,depth,rows>>
    /\ LET fin == b[depth+1]
           seen == Refresh(fin)
           cold == IF fin.generation > 0 THEN 3 ELSE IF fin.tip = 0 THEN 1 ELSE 2
           fresh == fin.generation > installed
       IN /\ worker' = seen /\ installed' = fin.generation
          /\ samples' = IF sec \in {Times[i] : i \in DOMAIN Times}
             THEN Append(samples,NodeInput \o
                    <<Len(samples)+1,fin.tip,fin.generation,seen.phase,seen.pin,seen.tip,
                      seen.read,seen.evidence,cold,IF fresh THEN fin.generation ELSE 0,
                      IF fresh THEN Record(fin).start ELSE 0>>)
             ELSE samples
NodeAction ==
    \/ /\ BuildBranches \/ Select \/ Finalize
       /\ UNCHANGED <<sec,worker,installed,samples>>
    \/ Poll
NodeNext ==
    /\ UNCHANGED <<prefix,old,new,delay>> /\ NodeAction
    /\ Exporting \/ samples' = samples \/ \E log \in Logs :
          Len(samples') <= Len(log) /\ samples' = SubSeq(log,1,Len(samples'))

\* Derive the expected state directly from the plan and the time. An
\* immediate reader stops at the first finalized recovery. A paused
\* reader can first see generation two, even at the same retained tip.
At(t) == CASE t < 2 -> 0 [] t = 2 -> 1 [] t = 3 -> 2 [] OTHER -> 3
First == CASE new \in {2,6,8} -> 1 [] new \in 10..13 -> 2
           [] new \in {1,4,5,9} -> 3 [] OTHER -> 4
ExpectedWorker(t) ==
    LET slow == prefix = 0 /\ delay = 1
        held == slow /\ t > 1 /\ t < 31
        stop == At(t) >= First /\ ~held
        last == IF held \/ (stop /\ slow) THEN 0 ELSE IF stop THEN First-1 ELSE At(t)
        target == Facts(new,last).tip
        access == CASE held \/ (stop /\ ~slow /\ t > First+1) -> 0
                    [] t = 1 /\ delay = 1 -> 2 [] OTHER -> 1
    IN [phase |-> IF stop THEN 3 ELSE IF target > 0 THEN 2 ELSE 1,
        pin |-> last, tip |-> target, read |-> access,
        evidence |-> IF stop THEN IF slow THEN Facts(new,3).generation ELSE 1 ELSE 0,
        retry |-> IF slow /\ t >= 1 THEN 31 ELSE 0]
ExpectedNode(i) ==
    LET t == Times[i]
        f == Facts(new,At(t))
        w0 == ExpectedWorker(t)
        cold == IF f.generation # 0 THEN 3 ELSE IF f.tip > 0 THEN 2 ELSE 1
        added == IF t = 0 THEN FALSE ELSE f.generation # Facts(new,At(t-1)).generation
    IN NodeInput \o <<i,f.tip,f.generation,w0.phase,w0.pin,w0.tip,w0.read,w0.evidence,cold,
                     IF added THEN f.generation ELSE 0,IF added THEN f.tip ELSE 0>>
NodeOrder ==
    /\ sec > 0 => worker = ExpectedWorker(sec-1) /\ installed = Facts(new,At(sec-1)).generation
    /\ \A i \in DOMAIN samples : samples[i] = ExpectedNode(i)
NodeSpec == NodeInit /\ [][NodeNext]_nodeVars /\ WF_nodeVars(NodeNext)
NodeProgress ==
    /\ [][worker.evidence > 0 => worker'.evidence = worker.evidence /\ worker'.phase = 3]_nodeVars
    /\ ((Exporting /\ sec = 0) ~> (sec = 32 /\ Len(samples) = 7))
NodeReport ==
    IF sec = 32 /\ (Exporting \/ samples \in Logs)
    THEN PrintT("ETNA " \o ToString(samples)) ELSE TRUE
===========================================================================
