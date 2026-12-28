--------------------------- MODULE DeliveryTrace ---------------------------
EXTENDS Etna, TLC, TraceData

\* All six processes advance. Repeat each handover with prompt relay
\* and with the same departing key's precommit held through the successor.
\* Prompt relay permits inclusion but only the successor establishes it.
VARIABLES at, sender, direct, origin, following, held, included, bond, history

Cases == IF Exporting THEN {<<138,4>>, <<139,0>>}
         ELSE {<<138,4>>, <<138,5>>, <<139,0>>, <<139,1>>}
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))

TraceInit ==
    /\ cfg \in {[x EXCEPT !.landTo = 46] : x \in Inputs}
    /\ cfg.rotation = 27
    /\ view = InitialView /\ boot = NewBoot /\ w = NewWal
    /\ StakeInit /\ inbox = InitialInbox /\ jobs = InitialJobs
    /\ \E pair \in Cases : at = pair[1] /\ sender = pair[2]
    /\ direct \in {0,1}
    /\ origin = 0 /\ following = 0 /\ held = FALSE /\ included = {}
    \* Only the positive/zero projection is observed. Each departing
    \* candidate holds a seat. Neither departing fallback key does.
    /\ bond = [Seated(2000) EXCEPT !.held = sender+1 \in Keys(Roster(7))]
    /\ history = <<>>

Tag(t) == CASE t = 6 -> 1 [] t = 7 -> 2
Flag(b) == IF b THEN 1 ELSE 0
Voters == Keys(Roster(origin))
Accountable == Keys(Roster(7))
Others == Voters \ {sender+1}
Allowed == IF held THEN Others ELSE Voters
VoteMask(keys) ==
    LET bit(i) == IF i \in keys THEN 2^(i-1) ELSE 0
    IN bit(1)+bit(2)+bit(3)+bit(4)+bit(5)+bit(6)
Sample(step) ==
    LET tip == Absolute(Applied)
        ready == tip > at
        charged == (Voters \ included) \cap Accountable
        cut == c.cuts[Applied-41]
    IN <<at,sender,direct,step,tip,Absolute(cut.height),Tag(origin),Tag(following),
         Weight(Roster(origin),sender+1),Flag(sender+1 \in Voters),Flag(~held),
         Flag(ready),Flag(sender+1 \in included),VoteMask(included),
         IF ready THEN VoteMask(charged) ELSE 0,
         Flag(bond.count > 0)>>
AppendView(step) == history' = Append(history,Sample(step)')

Advance ==
    /\ Next /\ Decided' <= Applied + 1 /\ ~c'.waitedForRecord /\ view'.at101 = "h101"
    /\ CASE Applied' = Applied \/ Absolute(Applied') < at ->
                 UNCHANGED <<origin,following,held,included,bond,history>>
          [] Absolute(Applied') = at ->
                 /\ origin' = f'.seats.last /\ following' = f'.seats.active
                 /\ held' = (direct = 0) /\ UNCHANGED <<included,bond>> /\ AppendView(1)
          [] Absolute(Applied') = at+1 ->
                 \* Equal weight within each roster allows a cardinality test.
                 /\ included' \in {v \in SUBSET Allowed : Enough(origin,Cardinality(v))}
                 /\ bond' = Charge(bond,sender+1 \notin included',DevnetRule)
                 /\ UNCHANGED <<origin,following,held>> /\ AppendView(2)
          [] OTHER -> \* The departing key was absent from the H+1 roster.
                 /\ bond' = Charge(bond,FALSE,DevnetRule)
                 /\ UNCHANGED <<origin,following,held,included>> /\ AppendView(4)

\* Delivery after the successor cannot edit its LastCommit or the EL mask.
Release ==
    /\ (held \/ direct = 1) /\ Absolute(Applied) = at+1
    /\ held' = FALSE /\ UNCHANGED bond /\ UNCHANGED <<vars,origin,following,included>> /\ AppendView(3)

TraceNext ==
    /\ Len(history) < 4 /\ UNCHANGED <<at,sender,direct>>
    /\ IF Len(history) = 2 THEN Release ELSE Advance
    /\ Compatible'

DeliveryOrder ==
    /\ Len(history) > 0 =>
        /\ sender+1 \in Voters /\ sender+1 \notin Keys(Roster(following))
        /\ 3 * Weight(Roster(origin),sender+1) < TotalPower(origin)
        /\ held = (direct = 0 /\ Len(history) <= 2)
        /\ origin = (IF at = 138 THEN 7 ELSE 6)
        /\ following = (IF at = 138 THEN 6 ELSE 7)
    /\ \A i \in DOMAIN history :
         LET row == history[i]
         IN /\ row[4] = i /\ row[10] = 1
            /\ row[11] = Flag(direct = 1 \/ i >= 3)
            /\ row[12] = Flag(i > 1)
            /\ i = 1 => SubSeq(row,13,16) = <<0,0,0,0>>
    /\ Len(history) >= 2 =>
        /\ included \subseteq Voters /\ Cardinality(included) \in 3..4
        /\ direct = 0 => included = Others
        /\ \A i \in 2..Len(history) :
              /\ history[i][13] = Flag(sender+1 \in included)
              /\ history[i][14] = VoteMask(included)
              /\ history[i][15] = VoteMask((Voters \cap Keys(Roster(7))) \ included)
              /\ history[i][16] = Flag(i < 4 /\ at = 138 /\ sender+1 \notin included)
    /\ Len(history) = 4 => Absolute(Applied) = at+2
Report ==
    IF Len(history) = 4 /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
=============================================================================
