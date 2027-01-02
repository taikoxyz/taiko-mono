--------------------------- MODULE PenaltyTrace ---------------------------
EXTENDS Etna, TLC, TraceData
VARIABLE history

\* Zero encodes the complete fallback group, which includes key 4.
\* For a candidate, report the tracked key's power after checking its peers.
SignerPower(tag) ==
    LET r == Roster(tag)
        ids == Keys(r)
    IN CASE ids = 1..4 /\ \A i \in 1..4 : Weight(r,i) = 1 -> 0
         [] ids = 3..6 /\ \A i \in (3..6) \ {MissKey} : Weight(r,i) = 2000 -> Weight(r,MissKey)
         [] OTHER -> Assert(FALSE, "Unexpected signing set")
Sample(r,h) ==
    LET p0 == r.post
    IN (CASE MissEligibility -> <<MissKey-1>> [] MissRetry -> <<cfg.rotation>> [] OTHER -> <<>>) \o
       <<h, IF p0.missed THEN 1 ELSE 0>> \o
       (IF MissRetry THEN <<IF p0.height # h THEN 1 ELSE 0>> ELSE <<>>) \o
       <<IF p0.bit THEN 1 ELSE 0,
         p0.bond.count, p0.bond.eff, IF p0.bond.held THEN 1 ELSE 0,
         p0.height, p0.full, p0.seats.stake>> \o
       (IF MissRetry THEN <<p0.bond.paid>> ELSE <<>>) \o
       <<SignerPower(r.last), SignerPower(r.active), SignerPower(r.queued), r.updates>>

\* Include the first window in the second comparison too. This keeps
\* the same outage attached to the recovered bond and rules out joining
\* two different runs. Check every unreported step in the prefix.
PrefixOK(prefix) ==
    /\ [prefix[Len(prefix)] EXCEPT !.changed = 0] = f.seats
    /\ \A i \in DOMAIN prefix :
         LET r == prefix[i]
             h == i + BeforeMiss.height
         IN /\ MissSafety(r.post,h)
            /\ r.last = MissSet(h) /\ r.active = MissSet(h+1) /\ r.queued = MissSet(h+2)
            /\ r.updates = MissChanges(h) /\ MissQuorum(r,h)
Observed(h) ==
    IF MissEligibility THEN h \in 117..140
    ELSE h \in 225..260 \/ h \in {269,270} \/ h \in 380..386
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
PenaltyInit ==
    /\ Init
    /\ \E prefix \in {MissPrefix} :
         LET kept == SelectSeq(prefix,LAMBDA r : Observed(r.post.height))
         IN /\ Assert(PrefixOK(prefix),"Inconsistent committed penalty history")
            /\ history = [i \in DOMAIN kept |-> Sample(kept[i],kept[i].post.height)]
PenaltyNext ==
    /\ CommitteeHeight < RotationTip /\ Next
    /\ Decided' <= Applied + 1 /\ ~c'.waitedForRecord /\ view'.at101 = "h101"
    /\ history' = IF CommitteeHeight' > CommitteeHeight /\ Observed(Absolute(CommitteeHeight'))
                  THEN Append(history,Sample(f'.seats,Absolute(CommitteeHeight'))) ELSE history
TraceInit == PenaltyInit /\ Compatible
TraceNext == PenaltyNext /\ Compatible'
Report ==
    IF CommitteeHeight = RotationTip /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history)) ELSE TRUE
==========================================================================
