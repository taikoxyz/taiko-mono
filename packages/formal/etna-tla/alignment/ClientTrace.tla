-------------------------- MODULE ClientTrace --------------------------
EXTENDS Etna, TLC, TraceData
VARIABLE history

\* Project A's ABCI calls at height 42. Other voters supply the decision.
\* Modes identify the kind of missing L1 reply or the changed landing field.
IsAnchor == Scenario = "Anchor"
Mode ==
    IF IsAnchor THEN CASE cfg.l1 = "lag" -> 1 [] cfg.l1 = "unreachable" -> 2 [] cfg.l1 = "timeout" -> 3
    ELSE CASE cfg.fault = "anchorEL" -> 6
           [] cfg.xHeight = 41 /\ cfg.fault = "none" -> 4
           [] cfg.xHeight = 42 -> 5
           [] cfg.landTo = 42 -> (CASE cfg.fault = "none" -> 7
                                    [] cfg.fault = "latestEL" -> 8
                                    [] cfg.fault = "recordEL" -> 9
                                    [] cfg.fault = "comet" -> 10
                                    [] cfg.fault = "recordPin" -> 25)

\* When X proves the same checkpoint, the model retains the old cut.
\* The header of X still moved to 101. Trust is polled separately.
Snapshot ==
    <<Applied, IF Applied = 42 /\ NeedsWitness(Decision) THEN Target.number ELSE 100,
      IF Applied = 42 THEN c.cuts[1].height ELSE ParentCut.height,
      c.final.height, c.final.pin, IF Trusted THEN 1 ELSE 0>>
Row(step,status) == Append(history, <<Mode,step,status>> \o Snapshot')

\* Compare immediate finality evidence and a wait followed by evidence.
\* Y inherits its anchor after another round.
AnchorRows ==
    CASE p.stage = "checking" /\ p'.stage # p.stage ->
            Row(1, IF p'.first.value = "nil" THEN 2 ELSE 1)
      [] Applied' = 42 \/ f'.gate = "halted" ->
            LET step == IF Decision = "Y" THEN 6
                        ELSE (IF f'.waited THEN 4 ELSE 2) + (IF Confirmed THEN 0 ELSE 1)
            IN Row(step, IF f'.gate = "halted" THEN 4 ELSE IF Decision = "Y" THEN 1 ELSE 3)
      [] OTHER -> history

\* The moved-anchor refusal is observed together with the local trust
\* check. For an independent landing, the first poll lacks slot 257.
\* A conflict at application stops FinalizeBlock before Commit. Applied
\* includes that attempt, so keep the previous durable head in this row.
CheckpointRows ==
    CASE CheckpointVote ->
            IF Polled42' THEN Row(7, IF XCut.height > 41 THEN 5 ELSE 6) ELSE history
      [] p.stage = "checking" /\ p'.stage # p.stage ->
            Row(7, IF p'.first.value = "X" THEN 1 ELSE 2)
      [] c'.final # c.final -> Row(8,7)
      [] Applied' = 42 /\ Applied = 41 ->
            IF c'.revoked THEN Append(history, <<Mode,9,8>> \o Snapshot) ELSE Row(9,3)
      [] ~c.waitedForRecord /\ c'.waitedForRecord -> Row(11,7)
      [] cfg.landTo = 42 /\ (c'.matched # c.matched \/ c'.revoked # c.revoked) ->
            LET record == Slot257(c.final)
            IN Row(10, IF ~c'.revoked THEN 9
                       ELSE IF record.pin # c.final.pin THEN 13
                       ELSE IF record.el # c.final.el THEN 10
                       ELSE IF c.final.el # BlockAt(f.blocks,42) THEN 11 ELSE 12)
      [] OTHER -> history

Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
Complete ==
    IF IsAnchor THEN Applied = 42 \/ f.gate = "halted"
    ELSE IF CheckpointVote THEN Polled42
    ELSE IF cfg.landTo = 0 THEN p.stage # "checking"
    ELSE c.revoked \/ c.matched.height = 42

TraceInit ==
    /\ Init /\ cfg.elReady
    /\ IsAnchor => cfg.peerX
    /\ CheckpointVote => BadX
    /\ history = <<>>
TraceNext ==
    /\ ~Complete /\ Next
    \* Only the scheduled calls are visible. The matching proposal uses
    \* a trusted parent. Modes 7 and 25 also expose a second missing
    \* read after the local commit, before the final reply.
    /\ c'.waitedForRecord => cfg.landTo = 42 /\ cfg.fault \in {"none","recordPin"}
    \* Y must work while A still cannot confirm 101. Otherwise a late
    \* Observe could hide a validator requiring finality even for Y.
    /\ IsAnchor /\ ~cfg.sameAnchor => UNCHANGED view
    /\ Mode = 4 /\ p.stage = "checking" /\ p'.stage # p.stage => Trusted
    /\ CheckpointVote => p'.alert /\ p'.precommit = "none"
    /\ Applied' <= 42
    /\ history' = IF IsAnchor THEN AnchorRows ELSE CheckpointRows
    /\ Compatible'

Report ==
    IF Complete /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
==========================================================================
