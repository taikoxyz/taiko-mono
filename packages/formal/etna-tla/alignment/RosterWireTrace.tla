-------------------------- MODULE RosterWireTrace --------------------------
EXTENDS SuccessorSteps, RosterSteps, TLC, TraceData
VARIABLES history, parent

Collect ==
    /\ parent' = RosterPost(parent,0)
    /\ UNCHANGED <<SuccessorVars,history>>
Bitmap == SeatMask(parent,embedded)
LocalStore == IF Applied = 42 THEN parent ELSE RosterPost(parent,Bitmap)
CommitteeRow == StakeRow(LocalStore)

\* B stores its first sufficient commit. A receives both precommits.
VotesAtB == IF Quorum(43,{"B"}) THEN {"B"} ELSE f.precommits[43]
Sample(event) ==
    IF event = 0 THEN UNCHANGED history
    ELSE LET row ==
             <<profile,cfg.b42,route,delivery,event,
               SeenA',SeenB',LiveB',embedded',Bitmap',Mask(f'.votes[43]),Mask(f'.precommits[43]),
               Decided' + 88,Applied' + 88,Power(43).B,
               IF Decided' < 43 THEN 0 ELSE IF "A" \in VotesAtB' THEN 2 ELSE 1,
               IF Applied' < 43 THEN 0 ELSE 2>> \o CommitteeRow'
         IN history' = Append(history,row)
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit ==
    /\ SuccessorStart /\ profile \in 1..3 /\ history = <<>> /\ parent = Before /\ Compatible
TraceNext ==
    /\ UNCHANGED profile
    /\ IF parent.height < 130 THEN Collect
       ELSE UNCHANGED parent /\ SuccessorStep(Sample) /\ Compatible'
RosterAccounting ==
    /\ parent.height >= 128 => parent.seats = Power(parent.height - 86)
    /\ Decided = 43 => VotesAtB \subseteq f.precommits[43] /\ Quorum(43,VotesAtB)
    /\ Applied >= 42 =>
        /\ LocalStore.full = 128 /\ LocalStore.seats = Power(42)
        /\ LocalStore.bond.eff + LocalStore.bond.paid = Unit
        /\ Applied = 43 => Bitmap < 3 /\ f.precommits[43] = {"A","B"}
Report ==
    IF Applied = 43 /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
============================================================================
