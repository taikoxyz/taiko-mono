---------------------- MODULE PersistenceTrace ----------------------
EXTENDS BlockPersistence, Sequences, TraceData, TLC
VARIABLES initial, target, cut, event, disk, history

\* A separate input set for independent runs includes the smallest
\* non-unit initial height and a large checkpoint, without unrolling it.
Driven == {<<1,1>>, <<7,7>>, <<7,8>>}
Cases == IF Exporting THEN Driven ELSE Driven \cup {<<2,2>>, <<1001,1001>>, <<1001,1002>>}
InitialReplay == TraceScenario = "InitialPersistence"
Row(step, d, outcome) ==
    <<initial,target,cut,step,d.app,d.block,d.state,d.response>> \o outcome
NoCalls == <<0,0,0,0,0>>
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log, 1, Len(history))
TraceInit ==
    /\ \E <<a,b>> \in Cases : initial = a /\ target = b
    /\ cut \in 1..5
    /\ event = 1 /\ disk = BeforeBlock(initial, target)
    /\ history = <<Row(1, disk, NoCalls)>> /\ Compatible

Persist ==
    /\ event < cut /\ event' = event + 1
    /\ disk' = CASE event = 1 -> WriteBlock(disk, target)
                 [] event = 2 -> WriteResponse(disk)
                 [] event = 3 -> WriteApplication(disk)
                 [] event = 4 -> WriteConsensus(disk)
    /\ history' = Append(history, Row(event', disk', NoCalls))
ColdOpen ==
    /\ event = cut /\ event' = 6 /\ UNCHANGED disk
    /\ history' = Append(history, Row(6, disk', NoCalls))
Handshake ==
    /\ event \in {6,7} /\ event' = event + 1
    /\ LET h == DiskHandshake(disk, IF InitialReplay THEN initial ELSE 1)
       IN /\ disk' = h.disk
          /\ history' = Append(history, Row(event', disk',
                    <<h.result, h.blocks, h.calls, h.calls, h.init>>))
TraceNext ==
    /\ UNCHANGED <<initial,target,cut>>
    /\ Persist \/ ColdOpen \/ Handshake
    /\ Compatible'

\* Weak fairness drives this finite test schedule through both handshakes.
\* A log filter can deliberately exclude all successors of a prefix.
diskVars == <<initial,target,cut,event,disk,history>>
DiskSpec == TraceInit /\ [][TraceNext]_diskVars /\ WF_diskVars(TraceNext)
DiskProgress == <> (~Exporting \/ event = 8)
\* The optional stronger goal requires convergence, including at the second open.
SuccessfulRecovery ==
    <> (event = 8 /\ disk.state = disk.block /\ disk.app = disk.block
        /\ history[Len(history)][9] = 1)

\* Check samples independently from the update rules. Even a later
\* successful handshake cannot erase a missing write at an earlier cut.
Interrupted == ~InitialReplay /\ initial = target /\ target > 1 /\ cut \in 2..4
PersistenceOrder ==
    LET n == Len(history)
        row == history[n]
        prior == IF target = initial THEN 0 ELSE target - 1
        at == IF event < 6 THEN event ELSE cut
        done == event >= 7 /\ ~Interrupted /\ cut >= 2
        applied == event = 7 /\ done /\ cut < 5
        live == IF applied /\ cut < 4 THEN 1 ELSE 0
    IN /\ n = (IF event < 6 THEN event ELSE cut + event - 5)
       /\ SubSeq(row, 1, 4) = <<initial,target,cut,event>>
       /\ row[5] = (IF at >= 4 \/ done THEN target ELSE prior)
       /\ row[6] = (IF at >= 2 THEN target ELSE prior)
       /\ row[7] = (IF at = 5 \/ done THEN target ELSE prior)
       /\ row[8] = (IF at >= 3 \/ done THEN 1 ELSE 0)
       /\ event <= 6 => SubSeq(row, 9, 13) = NoCalls
       /\ event >= 7 =>
            /\ row[9] = (IF Interrupted THEN 2 ELSE 1)
            /\ row[10] = (IF applied THEN 1 ELSE 0)
            /\ row[11] = live /\ row[12] = live
            /\ row[13] = (IF history[n-1][5] = 0 THEN 1 ELSE 0)
       /\ event = 8 => SubSeq(row, 5, 9) = SubSeq(history[n-1], 5, 9)
       /\ Exporting /\ event # 8 => ENABLED TraceNext
Report ==
    IF event = 8 /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
======================================================================
