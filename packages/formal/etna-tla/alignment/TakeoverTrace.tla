-------------------------- MODULE TakeoverTrace --------------------------
EXTENDS Etna, TLC, TraceData
VARIABLE history

\* Rust key i has ordinal i+1. Check every key and normalized power before
\* encoding a set, even if a different member would give the same delta.
Matches(r, ids, power) ==
    /\ Len(r) = Cardinality(ids) /\ Keys(r) = ids
    /\ \A i \in DOMAIN r : r[i][2] = power
SeatTag(tag) ==
    LET r == Roster(tag)
    IN CASE Matches(r,3..5,2) -> 0  \* Vacancy
         [] Matches(r,3..6,2) -> 1  \* Original
         [] Matches(r,2..5,2) -> 2  \* Replacement
         [] Matches(r,1..4,1) -> 3  \* Fallback
         [] OTHER -> Assert(FALSE, "Unrecognized devnet keys or powers")
\* StakeSwitch encodes fallback as 1 and the original bonds as 2.
CommitteeTag(tag) == CASE SeatTag(tag) = 3 -> 1 [] SeatTag(tag) = 1 -> 2

\* The devnet keeps running between the two windows. Check every intervening
\* store step with unchanged stakes and tie the second seed to the first tip.
QuietStores ==
    IF SeatTurnover /\ CommitteeHeight = RotationTip THEN
        LET at(h) == [f.seats.post EXCEPT !.height = h]
        IN /\ f.seats.post.height = 260
           /\ BeforeRefresh = at(371)
           /\ \A h \in 261..379 : AdvancePost(at(h-1),h) = at(h)
    ELSE TRUE

Sample ==
    LET seats == f.seats
        post == seats.post
        anchor == c.cuts[Applied-41]
    IN IF SeatWindow THEN
       <<Absolute(Applied), post.exitAt, SeatTag(post.live.members), post.live.stake,
         post.height, post.full, SeatTag(post.seats.members), post.seats.stake,
         SeatTag(seats.last), SeatTag(seats.active), SeatTag(seats.queued),
         seats.updates, Absolute(anchor.height)>>
    ELSE <<Absolute(Applied), seats.post.height, seats.post.seats.stake,
         MinimumAt(anchor), CommitteeTag(seats.last), CommitteeTag(seats.active),
         CommitteeTag(seats.queued), seats.updates,
         IF Applied >= 53 THEN Absolute(anchor.height) ELSE 0,
         Absolute(inbox.start), seats.post.full>>
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))

TraceInit == Init /\ history = (IF SeatWindow THEN <<>> ELSE <<Sample>>) /\ Compatible
TraceNext ==
    /\ CommitteeHeight < RotationTip /\ Next
    /\ Decided' <= Applied + 1 /\ ~c'.waitedForRecord /\ view'.at101 = "h101"
    /\ history' = IF CommitteeHeight' > CommitteeHeight
                     /\ (~SeatWindow \/ CommitteeHeight' >= 53)
                  THEN Append(history, Sample') ELSE history
    /\ Compatible'
Report ==
    IF CommitteeHeight = RotationTip /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
==========================================================================
