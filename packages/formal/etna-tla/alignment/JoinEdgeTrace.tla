--------------------- MODULE JoinEdgeTrace ---------------------
EXTENDS Etna, TLC, TraceData
VARIABLE position

\* The projected state includes the fixture inputs and timer gate.
\* The eight middle fields are the status, disk and file observations.
Relative(h) == IF h = 0 THEN 0 ELSE h - InitialStart
View ==
    LET phase == IF WorkerReady THEN 2 ELSE IF TrustTarget = Unmatched THEN 0 ELSE 1
    IN <<Relative(cfg.base), boot.root.pin, boot.session, c.final.pin,
         Relative(Applied), Relative(boot.root.height - 2), Relative(boot.root.height),
         phase, Relative(TrustTarget.height), IF boot.record = EmptyRecord THEN 0 ELSE 1,
         TrustTarget.pin, Relative(boot.published), IF boot.paused THEN 1 ELSE 0>>

TraceInit == Init /\ position = 0

\* Export the relation first. On playback, move to a child of this exact
\* observation prefix. Different histories can have identical last rows.
EmitEdge(step, before, after) ==
    IF Exporting
    THEN /\ UNCHANGED position
         /\ PrintT("ETNA " \o ToString(<<<<step>> \o before, <<step>> \o after>>))
    ELSE LET tree == CHOOSE t \in Logs : TRUE
             choices == tree[position + 1]
         IN \E i \in DOMAIN choices :
            /\ choices[i][2] = <<step>> \o after
            /\ position' = choices[i][1]

\* Only replies at the current finalized view. Store installation and
\* supervisor activation are silent in the direct ABCI driver.
Drive ==
    /\ Next
    /\ IF boot.root = EmptyRoot
       THEN \/ FinalizeLanding /\ UNCHANGED position
            \/ Start /\ EmitEdge(1, View', View')
       ELSE \/ (InspectStores \/ VerifyOffline \/ SaveStore \/ FinishJoin) /\ UNCHANGED <<View,position>>
            \/ (FirstBlock \/ SecondBlock \/ CatchUp) /\ EmitEdge(2, View, View')
            \/ PollTarget /\ EmitEdge(IF boot'.record = EmptyRecord THEN 4 ELSE 3, View, View')
            \/ FinalizeLanding /\ EmitEdge(5, View, View')
            \/ MissFinality /\ EmitEdge(6, View, View')
            \/ RetryTime /\ EmitEdge(8, View, View')
            \/ ResumeJoin /\ EmitEdge(11, View, View')

\* A finite or incompatible prefix may stop. Its missing descendants
\* still fail the caller's exact comparison of reached positions.
TraceNext == Drive \/ (~Exporting /\ UNCHANGED <<vars,position>>)
Report ==
    IF Exporting \/ position = 0 THEN TRUE
    ELSE PrintT("ETNA " \o ToString(<<<<position>> \o View>>))
===================================================================
