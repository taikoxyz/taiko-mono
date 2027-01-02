----------------------- MODULE UnzenStartTrace -----------------------
EXTENDS Etna, TLC, TraceData
VARIABLES lag, advance, history, node

\* START-10-4/20. Translate StateSync's generation-zero origin to the
\* fixture's last Unzen block. The EL starts one block behind or with a
\* dropped preconfirmation at the same height as Etna's first proposal.
OriginS == 120
FirstEtna == OriginS + 1
RecordAt == 64
Tip == RecordAt + advance
Flag(b) == IF b THEN 1 ELSE 0
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit ==
    /\ Init /\ cfg.join = "origin" /\ cfg.fault # "originComet"
    /\ lag \in 0..1 /\ advance \in 0..1 /\ (Exporting => lag = advance)
    /\ node = [el |-> IF lag = 1 THEN OriginS - 1 ELSE FirstEtna,
               dropped |-> lag = 0, head |-> 0, anchor |-> 0, pin |-> 0,
               verified |-> FALSE, initial |-> 0, comet |-> 0, signed |-> 0,
               signStep |-> 0, confirmed |-> 0]
    /\ history = <<>> /\ Compatible

\* The handshaker sees Info height zero until the first Commit. Asking
\* the launcher whether the key must wait never advances FilePV.
Gate(n) == IF n.verified /\ CanResumeAt(n.head,n.signed,FALSE) THEN 2 ELSE 1
SampleSwitch(event,slots) ==
    LET n == node'
        gate == IF event \in {2,3,4,9,10} THEN Gate(n) ELSE 0
    IN history' = Append(history,<<lag,advance,event,n.el,Flag(n.dropped),n.head,n.anchor,
                                  n.pin,slots,Flag(n.verified),gate,n.initial,n.comet,
                                  n.signed,n.signStep,n.confirmed>>)
\* SYNC-9-5a. The first implementation read can fail temporarily.
\* Repeat both reads at S, using the retry's finalized L1 observation.
Probe(pin,slots,event) ==
    /\ node' = [node EXCEPT !.pin = pin, !.verified = (slots = 2 /\ Trusted')]
    /\ SampleSwitch(event,slots)

\* Project two ordinary round-zero blocks beyond StateSync's origin.
\* The first is signed before it is installed. Only the second supplies
\* the first block's canonical LastCommit.
InstallBlock(h) ==
    /\ node.verified /\ node.head + 1 = h
    /\ node' = [node EXCEPT !.el = h, !.dropped = FALSE, !.head = h,
                !.anchor = Tip, !.comet = h, !.signed = h, !.signStep = 3,
                !.confirmed = node.comet]
    /\ UNCHANGED vars

Step(event) ==
    CASE event = 1 -> /\ Next /\ SyncEL
                      /\ node' = [node EXCEPT !.el = OriginS + (boot'.head - InitialStart)]
                      /\ SampleSwitch(event,0)
      [] event = 2 -> /\ Next /\ (Start \/ RetryImport) /\ boot'.stage = "genesis"
                      /\ node' = [node EXCEPT !.head = OriginS,
                                  !.initial = FirstEtna, !.anchor = RecordAt]
                      /\ SampleSwitch(event,0)
      [] event = 3 -> /\ s.phase = "checking" /\ Probe(RecordAt,1,event)
                      /\ UNCHANGED vars
      [] event = 4 -> /\ Next /\ ReadRecord /\ ~c'.waitedForRecord
                      /\ Probe(Tip,2,event)
      [] event = 5 -> /\ node.verified /\ Next /\ Activate
                      /\ UNCHANGED node /\ SampleSwitch(event,0)
      [] event = 6 -> /\ node.verified /\ s.phase = "live"
                      /\ node' = [node EXCEPT !.signed = node.initial, !.signStep = 2]
                      /\ UNCHANGED vars /\ SampleSwitch(event,0)
      [] event = 7 -> /\ InstallBlock(node.signed) /\ SampleSwitch(event,0)
      [] event = 8 -> /\ InstallBlock(node.head+1) /\ SampleSwitch(event,0)
      \* Restart just the ABCI app. The new trust worker must match the
      \* original checkpoint again even though the launcher kept FilePV.
      [] event = 9 -> /\ node' = [node EXCEPT !.verified = FALSE, !.pin = 0]
                      /\ s' = [s EXCEPT !.phase = "checking"]
                      /\ c' = [c EXCEPT !.matched = Unmatched]
                      /\ UNCHANGED <<cfg,p,chain,f,view,inbox,jobs,boot,w>>
                      /\ SampleSwitch(event,0)
      [] event = 10 -> /\ ~Trusted /\ Next /\ ReadRecord /\ ~c'.waitedForRecord
                       /\ Probe(Tip,2,event)

Done == Len(history) = 9 + lag
TraceNext ==
    /\ ~Done /\ UNCHANGED <<lag,advance>>
    /\ LET ev == Len(history) + 2 - lag IN
       CASE ev = 1 /\ boot.stage = "start" ->
              \* Supply the lagging EL before the first try_start.
              /\ IF boot.head = InitialStart
                 THEN /\ boot' = [boot EXCEPT !.head = InitialStart - 1]
                      /\ UNCHANGED <<cfg,p,chain,f,view,c,s,inbox,jobs,w>>
                 ELSE Next /\ Start
              /\ UNCHANGED <<history,node>>
         [] ev = 3 /\ s.phase = "joining" ->
              /\ Next /\ (GenesisReplay \/ FinishJoin) /\ UNCHANGED <<history,node>>
         [] OTHER -> Step(ev)
    /\ Compatible'

SwitchOrder ==
    /\ Exporting /\ ~Done => ENABLED TraceNext
    /\ \A i \in DOMAIN history :
          LET r == history[i]
              ev == r[3]
          IN /\ (r[5] = 1) <=> lag = 0 /\ ev < 7
             /\ ev = 1 => r[4] = OriginS /\ r[6] = 0 /\ r[12] = 0
             /\ ev > 1 => r[12] = FirstEtna /\ r[6] >= OriginS
             /\ ev \in {2,3,9} => r[10] = 0 /\ r[11] = 1
             /\ ev = 3 => r[9] = 1 /\ r[8] = RecordAt
             /\ ev \in {4,10} => r[9] = 2 /\ r[8] = Tip /\ r[10] = 1 /\ r[11] = 2
             /\ ev \in 2..6 => r[6] = OriginS /\ r[7] = RecordAt /\ r[13] = 0
             /\ ev < 6 => r[14] = 0 /\ r[15] = 0
             /\ ev = 6 => r[14] = FirstEtna /\ r[15] = 2 /\ r[10] = 1
             /\ ev >= 7 => r[4] = r[6] /\ r[6] = r[13] /\ r[7] = Tip
                           /\ r[14] = r[6] /\ r[15] = 3
             /\ r[16] = IF ev < 8 THEN 0 ELSE FirstEtna
    /\ Done => node.comet = FirstEtna+1 /\ node.verified
Report ==
    IF Done /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history)) ELSE TRUE
====================================================================
