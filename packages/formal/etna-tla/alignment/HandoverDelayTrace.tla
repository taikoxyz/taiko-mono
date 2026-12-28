----------------------- MODULE HandoverDelayTrace -----------------------
EXTENDS Etna, TraceData

VARIABLES target, restartAt, history, bond, returned

\* Extend the StakeSwitch return path to H144, one successor beyond the
\* last observed vote. The comparison drives only the process schedule.
TraceInit ==
    /\ cfg \in {[x EXCEPT !.landTo = 49] : x \in Inputs}
    /\ cfg.rotation = 27
    /\ view = InitialView /\ boot = NewBoot /\ w = NewWal
    /\ StakeInit /\ inbox = InitialInbox /\ jobs = InitialJobs
    /\ target \in {3,5} /\ restartAt \in (IF target = 3 THEN 138..140 ELSE {140})
    /\ history = <<>> /\ bond = Seated(2000) /\ returned = 0

\* Project one member out of four equal powers. Rotation counts a
\* quorum prefix. Within a tie any three can form it, so also require
\* sufficient actual remaining power on every path without this vote.
PowerOf(tag) == Weight(Roster(tag),target+1)
AvailableWithout(tag) == TotalPower(tag) - PowerOf(tag)
Tag(tag) == CASE tag = 6 -> 1 [] tag = 7 -> 2
Flags(h) == IF h = 137 THEN {1} ELSE IF h <= restartAt THEN {0} ELSE {0,1}

\* H+1 supplies the precommit and bitmap for H. Read H's sets before
\* the successor moves the active and queued committees forward.
ObserveVote(h,signed) ==
    LET r == f.seats
        cut == c.cuts[Applied-41]
        power == PowerOf(r.last)
        bit == power > 0 /\ signed = 0
        localTip == IF h <= restartAt THEN 137 ELSE h
    IN /\ bond' = Charge(bond,bit,DevnetRule)
       /\ returned' = IF returned = 0 /\ h > restartAt /\ signed = 1 THEN h ELSE returned
       /\ history' = Append(history,
             <<target,restartAt,h,Absolute(cut.height),MinimumAt(cut),
               Tag(r.last),Tag(r.active),Tag(r.queued),r.updates,power,
               localTip,signed,IF bit THEN 1 ELSE 0,bond'.count,returned'>>)

Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceNext ==
    /\ CommitteeHeight < RotationTip /\ Next
    /\ Decided' <= Applied + 1 /\ ~c'.waitedForRecord /\ view'.at101 = "h101"
    /\ UNCHANGED <<target,restartAt>>
    /\ IF Applied' > Applied /\ Absolute(Applied) >= 137 THEN
           \E signed \in Flags(Absolute(Applied)) : ObserveVote(Absolute(Applied),signed)
       ELSE UNCHANGED <<history,bond,returned>>
    /\ Compatible'

DelaySafety ==
    LET h == Absolute(Applied)
        set == f.seats.last
    IN /\ 3 * PowerOf(set) < TotalPower(set)
       /\ 3 * AvailableWithout(set) > 2 * TotalPower(set)
       /\ bond.held /\ bond.eff = 2000 /\ bond.count < DevnetRule.every
       /\ h >= 137 => Len(history) = h - 137
       /\ h = 139 => bond.count = 1
       /\ h = 140 =>
            bond.count = IF target = 3 /\ history[3][12] = 0 THEN 2 ELSE 0
       /\ h > 137 =>
            LET row == history[Len(history)]
            IN /\ row[11] = IF h-1 <= restartAt THEN 137 ELSE h-1
               /\ h-1 > 137 /\ h-1 <= restartAt => row[12] = 0
               /\ row[12] = 1 => row[10] > 0
               /\ row[13] = IF row[12] = 0 /\ (h-1 # 139 \/ target = 3) THEN 1 ELSE 0
       /\ returned # 0 => returned > restartAt /\ returned < h

Report ==
    IF CommitteeHeight = RotationTip /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
=========================================================================
