-------------------------- MODULE ResumeChainTrace --------------------------
EXTENDS Etna, TLC, TraceData
VARIABLES root, late, running, history

\* FullNodeResume starts with a retained store at 41, peers through 43
\* and an intermediate landing at 40 or 41. Translate 41 to H, where
\* the full node stopped after its original checkpoint reached the limit.
\* Two initial observations supply that join and the intervening landing.
Stopped == root + cfg.limit
Shift(h) == Stopped + h - 41
Key == <<root, 41-cfg.base, late>>
Offer == ResumePublication(root, Stopped)

\* Columns after the three inputs are event, local height, L1 inclusion,
\* L1 finality, ready match, first Comet block, first ABCI state, retained
\* bootstrap target and offered file. Zero means no observation or file.
\* At a stable pressure limit the anchor checkpoint is the retained ABCI
\* floor. Comet keeps its first block above the bootstrap base.
ReadyRow(event,head,inc,fin,hit,file) ==
    Key \o <<event, head, inc, fin, hit, root-1, fin, root, file>>
DiskRow(event,inc,fin,file) ==
    Key \o <<event, Stopped, inc, fin, 0, 0, root, root, file>>
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit ==
    /\ Init /\ root \in 3..4 /\ late \in 0..1
    /\ Exporting => Key \in {<<3,1,0>>, <<4,0,1>>}
    /\ running = FALSE
    /\ history = <<ReadyRow(1,Stopped,root,root,root,ResumePublication(root,root-2)),
                   DiskRow(2,Shift(Frontier),Shift(c.final.height),root)>>
    /\ Compatible

\* Withhold finality in the late case until a fresh worker has matched
\* the intermediate checkpoint and both missing commits have replayed.
IncludeNext ==
    /\ ~running /\ Next /\ Include /\ UNCHANGED running
    /\ history' = Append(history,DiskRow(3,Shift(Frontier'),Shift(c'.final.height),root))
Release ==
    /\ Next /\ FinalizeLanding /\ UNCHANGED running
    /\ IF late = 1 THEN running /\ Trusted /\ Applied = 43 ELSE ~running
    /\ history' = Append(history,Key \o <<7,0,Shift(Frontier'),Shift(c'.final.height),0,0,0,0,0>>)
Launch ==
    /\ ~running /\ Frontier = 43 /\ (c.final.height < Frontier <=> late = 1)
    /\ running' = TRUE /\ UNCHANGED vars
    /\ history' = Append(history,DiskRow(4,Shift(Frontier),Shift(c.final.height),Offer))
ReplayPrefix ==
    /\ running /\ Next /\ (CheckAnchor \/ Apply) /\ UNCHANGED running
    /\ IF Applied' = Applied THEN UNCHANGED history
       ELSE history' = Append(history,Key \o
           <<5,Shift(Applied'),Shift(Frontier'),Shift(c'.final.height),0,0,0,0,0>>)
\* Project two replays from the retained head. The rest of the suffix
\* is checked in the devnet at each pressure hold, outside the model's
\* 41..43 window. Only sample the worker after reaching the hold.
ObserveMatch ==
    /\ running /\ Applied = 43 /\ Next /\ ReadRecord /\ Trusted' /\ UNCHANGED running
    /\ LET event == IF c'.final.height = Frontier' THEN 8 ELSE 6
           fin == Shift(c'.final.height)
       IN history' = Append(history,ReadyRow(event, fin+cfg.limit, Shift(Frontier'), fin,
                                            Shift(c'.matched.height), Offer))
TraceNext ==
    /\ IncludeNext \/ Launch \/ Release \/ ReplayPrefix \/ ObserveMatch
    /\ UNCHANGED <<root,late>>
    /\ Compatible'
Complete == running /\ Trusted /\ c.final.height = 43
ResumeOrder ==
    /\ running => Frontier = 43 /\ Offer = 0
    /\ Trusted => running /\ c.matched.height <= Applied /\ Applied = 43
    \* The late schedule needs an actual match at the intermediate hold.
    \* Completing the two replayed heights alone does not establish it.
    /\ late = 1 /\ c.final.height = 43 =>
          /\ running /\ Applied = 43
          /\ \E i \in DOMAIN history : history[i][4] = 6 /\ history[i][8] = Shift(cfg.base)
    /\ \A i \in DOMAIN history :
          LET row == history[i]
          IN /\ row[4] \in {1,2,3,4,6,8} => row[11] = root
             /\ row[4] \in {1,6,8} =>
                   /\ row[8] = row[7] /\ row[5] = row[8] + cfg.limit
                   /\ row[9] = root - 1 /\ row[10] = row[8]
    /\ Complete => c.matched = c.included /\ history[Len(history)][4] = 8
Report ==
    IF Complete /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
============================================================================
