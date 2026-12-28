---------------------------- MODULE AheadSteps ----------------------------
EXTENDS RosterSteps
VARIABLES ahead, ledger, children

\* The peer keeps its saved flag and the original header at each height.
\* Subsequent local votes cannot change those historical observations.
PeerHeight == IF f.received = "none" THEN 129 ELSE Decided + 88
Flag(votes) == IF "A" \in votes THEN 2 ELSE 1
AheadStart ==
    /\ LateStart /\ route \in {3,4} /\ Quorum(42,{"B"})
    /\ ahead \in 1..2 /\ profile \in 1..3 /\ ledger = Before
    /\ children = [h \in 43..44 |-> [flag |-> 0, miss |-> 3, seen |-> 0]]

\* B builds from its actual parent. Freeze the embedded vote and the
\* bitmap before A can add any vote. Keep the ledger unchanged until
\* B consumes its own precommit and applies the block.
AdvancePeer(RecordEvent(_)) ==
    LET h == Decided + 1
        flag == Flag(IF h = 43 THEN p.second ELSE f.precommits[h-1])
    IN IF f.votes[h] = {} THEN
           /\ Prevote("B") /\ UNCHANGED ledger
           /\ children' = [children EXCEPT ![h] =
                    [flag |-> flag, miss |-> SeatMask(ledger,flag), seen |-> 0]]
           /\ RecordEvent(8)
       ELSE IF f.precommits[h] = {} THEN
           /\ Precommit("B") /\ UNCHANGED <<ledger, children>> /\ RecordEvent(9)
       ELSE /\ DecideLater
            /\ children' = [children EXCEPT ![h].seen = Flag(f.precommits[h])]
            /\ ledger' = RosterPost(ledger,children[h].miss) /\ RecordEvent(10)
OriginalHeight(RecordEvent(_)) ==
    /\ Schedule /\ UNCHANGED children
    /\ ledger' = IF f.received # f'.received THEN RosterPost(ledger,0) ELSE ledger
    /\ RecordEvent(LateEvent)
AheadStep(RecordEvent(_)) ==
    /\ UNCHANGED <<profile,route,ahead>> /\ Applied = 41
    /\ IF ledger.height < 129 THEN
           /\ ledger' = RosterPost(ledger,0)
           /\ UNCHANGED <<vars,children>> /\ RecordEvent(0)
       ELSE /\ Next
            /\ IF p.stage = "waiting" /\ f.received # "none" /\ Decided < 42 + ahead
               THEN AdvancePeer(RecordEvent) ELSE OriginalHeight(RecordEvent)

CommittedLedger ==
    /\ ledger.height >= 129 =>
        /\ ledger.height = PeerHeight /\ ledger.full = 128
        /\ \A h \in 42..44 : ledger.seats = Power(h)
        /\ ledger.bond.eff + ledger.bond.paid = Unit
    /\ \A h \in 43..44 : Decided >= h =>
           children[h].seen = 1 /\ "B" \in f.precommits[h] /\ Quorum(h,{"B"})
    /\ Applied >= 42 => Decided = 42 + ahead /\ f.blocks[1] = "Y"
===========================================================================
