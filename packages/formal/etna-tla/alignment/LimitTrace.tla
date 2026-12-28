----------------------------- MODULE LimitTrace -----------------------------
EXTENDS CatchUpSteps, TLC, TraceData
VARIABLES samples, arrival, peerFinal, peerMatched

\* Probe the next unsigned proposal without extending the voting window.
\* A builds against its own finalized L1. B checks the very same witness
\* against B's view. Neither operation advances the checkpoint worker.
LimitSample ==
    LET h == Applied + 1
        flag == Flag(f.precommits[Applied])
        build == Within(h,c.final) /\ Ancestor(c.final,f.blocks)
        acceptB == build /\ c.final = peerFinal /\ Ancestor(c.final,chain)
    IN <<Applied + 88, PeerHeight,
         c.cuts[3].height + 88, Frontier + 88, c.final.height + 88, peerFinal.height + 88,
         c.matched.height + 88, peerMatched.height + 88, IF build THEN 1 ELSE 0,
         IF build THEN 1 ELSE 2, IF acceptB THEN 1 ELSE 2, flag,
         IF build THEN SeatMask(local,flag) ELSE 3>>

Compatible ==
    Exporting \/ \E log \in Logs :
        Len(samples) <= Len(log) /\ samples = SubSeq(log,1,Len(samples))
TraceInit ==
    /\ CatchUpStart /\ arrival \in 1..2 /\ samples = <<>>
    /\ peerFinal = ParentCut /\ peerMatched = ParentCut /\ Compatible

\* Advance one finalized view at a time. Both workers read the same
\* retained checkpoint only after the two views converge.
ObserveLimit ==
    /\ Len(samples) \in 1..4
    /\ UNCHANGED <<history,path,local,ledger,children,profile,route,ahead>>
    /\ CASE Len(samples) = 1 ->
                Next /\ Include /\ UNCHANGED <<peerFinal,peerMatched>>
         [] Len(samples) \in 2..3 ->
                IF Len(samples) = arrival + 1
                THEN Next /\ FinalizeLanding /\ UNCHANGED <<peerFinal,peerMatched>>
                ELSE UNCHANGED vars /\ peerFinal' = c.included /\ UNCHANGED peerMatched
         [] OTHER ->
                /\ Next /\ ReadRecord /\ c'.matched = c.final
                /\ peerFinal = c.final /\ Ancestor(peerFinal,chain)
                /\ UNCHANGED peerFinal /\ peerMatched' = peerFinal

TraceNext ==
    /\ UNCHANGED arrival
    /\ IF Applied < 44 THEN CatchUpStep /\ UNCHANGED <<peerFinal,peerMatched>>
       ELSE ObserveLimit
    /\ samples' = IF Applied' < 44 THEN samples ELSE
           Append(samples,<<profile,route,path,arrival,Len(samples)+1>> \o LimitSample')
    /\ Compatible'

LimitSafety ==
    /\ peerMatched.height <= peerFinal.height /\ peerFinal.height <= Frontier
    /\ Applied = 44 =>
        /\ AtRosterLimit /\ Decided = Applied /\ Within(44,c.cuts[3])
        /\ ~Within(46,c.final) /\ ~Within(46,peerFinal)
        /\ Len(samples) = 5 => c.matched = c.included /\ peerMatched = c.included
Report ==
    IF Len(samples) = 5 /\ (Exporting \/ samples \in Logs)
    THEN PrintT("ETNA " \o ToString(samples))
    ELSE TRUE
=============================================================================
