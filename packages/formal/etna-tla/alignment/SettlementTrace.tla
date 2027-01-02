-------------------------- MODULE SettlementTrace --------------------------
EXTENDS Etna, TLC, TraceData
VARIABLE history

\* One initial row and one per observable action, including reverts.
\* Record 42 is the only height that can be landed in either generation.
Race == Scenario = "RecoveryRace"
ParentAt(h) == IF h \in DOMAIN inbox.records THEN inbox.records[h].parent ELSE 0
Snapshot ==
    <<Frontier, inbox.generation, inbox.nonce>> \o [i \in 1..5 |-> ParentAt(39+i)]
    \o <<inbox.start, IF 42 \in DOMAIN inbox.records THEN inbox.records[42].generation ELSE 0,
         ParentAt(45)>>
\* Row columns are p, h, trial, result, then Snapshot. Trial and result
\* use zero-based indices. TraceData takes TrialNames from the runner.
ResultNames == <<"ok","settled","missing","count","frontier","proof","signal",
                 "range","moved","cancelled","expired">>
Code(names, name) == (CHOOSE i \in DOMAIN names : names[i] = name) - 1

\* Check the actual delivered packet before reducing it to a trial number.
\* Both kinds of bad cut return "frontier" even when their fields are swapped.
MatchesTrial(tx, trial) ==
    LET full == jobs.saved[1]
        i == Frontier - full.parent.height
    IN CASE trial \in {"original","writeFailure"} -> tx = full
         [] trial = "gap" -> tx = Packet(42,44)
         [] trial = "short" -> tx = [full EXCEPT !.leaves = Tail(@)]
         [] trial = "suffix" -> tx = [full EXCEPT !.payload = SubSeq(@,i+1,Len(@))]
         [] trial = "parentComet" ->
              /\ tx.parent.comet # full.parent.comet
              /\ [tx EXCEPT !.parent.comet = full.parent.comet] = full
         [] trial = "wrongComet" ->
              /\ tx.leaves[i].comet # full.leaves[i].comet
              /\ [tx EXCEPT !.leaves[i].comet = full.leaves[i].comet] = full
         [] trial \in {"wrongEL","interior"} ->
              LET k == IF trial = "interior" THEN 1 ELSE i
              IN /\ tx.leaves[k].el # full.leaves[k].el
                 /\ [tx EXCEPT !.leaves[k].el = full.leaves[k].el] = full

Canonical ==
    /\ SubSeq(history[Len(history)],5,15) = Snapshot
    /\ ~Race /\ ~CommitRefresh => inbox.generation = 0
    /\ inbox.start = IF inbox.generation = 0 THEN 39 ELSE IF CommitRefresh THEN 42 ELSE 41
    /\ DOMAIN inbox.records \subseteq 40..(IF CommitRefresh THEN 45 ELSE 44)
    /\ \A h \in DOMAIN inbox.records :
         /\ inbox.records[h].generation = IF h <= inbox.start THEN 0 ELSE inbox.generation
         /\ inbox.records[h].leaf = Leaf(h,BlockAt(chain,h))
    /\ inbox.signal = Signal(inbox.records[Frontier].leaf)

\* For land, the first pair is the actual packet interval. For recover
\* it is the authorized checkpoint and nonce, frozen before the race.
Row(lo,hi,trial,result) ==
    <<lo,hi,Code(TrialNames,trial),Code(ResultNames,result)>> \o Snapshot'
RecordCall ==
    CASE jobs'.result # jobs.result ->
           LET tx == jobs'.sent[1]
           IN Append(history, Row(tx.parent.height,tx.tip.height,jobs'.test,jobs'.result))
      [] jobs'.auth # jobs.auth ->
           LET result == IF jobs'.auth = "recovered" THEN "ok" ELSE jobs'.auth
           IN Append(history, Row(AuthorizedHeight,0,"recover",result))
      [] jobs'.auth = jobs.auth /\ inbox'.nonce # inbox.nonce ->
           Append(history, Row(0,0,"invalidate","ok"))
      [] jobs'.expired # jobs.expired -> Append(history, Row(0,0,"expire","ok"))
      [] jobs'.result = jobs.result /\ Frontier' # Frontier ->
           Append(history, Row(Frontier,Frontier',IF Race THEN "fresh" ELSE "original","ok"))
      [] OTHER -> history

\* TraceData supplies complete Foundry observations for replay. During
\* export there is no restriction on the observed prefixes.
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit ==
    /\ Init
    /\ history = << <<0,0,0,0>> \o Snapshot >>
    /\ Compatible
\* Both competing operations must finish. A successful recovery can
\* still be followed by a new landing after the saved packet was tried.
Complete == jobs.result # "pending" /\ (~(Race \/ CommitRefresh) \/ jobs.auth # "pending")
TraceNext ==
    /\ ~Complete \/ (Race /\ jobs.auth = "recovered" /\ Frontier = 41)
    /\ Next
    /\ IF jobs'.result # jobs.result
       THEN Assert(MatchesTrial(jobs'.sent[1],jobs'.test), "Wrong settlement input for " \o jobs'.test)
       ELSE TRUE
    /\ history' = RecordCall
    /\ Compatible'

Report ==
    IF Complete /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
============================================================================
