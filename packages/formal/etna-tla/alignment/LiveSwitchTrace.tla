--------------------------- MODULE LiveSwitchTrace ---------------------------
EXTENDS PressureSteps
VARIABLES start, stale, early, phase, observed, written, sealed, oldHead, online

\* Before the new chain starts, only the Unzen EL, the write of S and
\* its finality are visible. The prepared pressure window remains idle.
\* Its 40 is S and 41 is the first Etna successor. The fixture compares
\* that first block and its canonical vote once S+2 is committed.
SwitchInit ==
    /\ WindowInit(ProofWindow)
    /\ start \in 1..2 /\ stale \in 0..1 /\ early \in 0..1
    /\ Exporting => ((stale = early) = (start = 2))
    /\ phase = "unwritten" /\ observed = <<>>
    /\ written = FALSE /\ sealed = FALSE /\ oldHead = stale /\ online = FALSE

Height(h) == start + (h-40)
InitialHeight == IF sealed THEN Height(InitialStart)+1 ELSE 0

SampleSwitch(event) ==
    LET shown == online'
        visible == written'
        record == inbox'.records[Frontier']
        reached == IF sealed' THEN Height(c'.final.height) ELSE 0
        el == IF event <= 3 THEN start+oldHead' ELSE Height(Applied')
    IN observed' = Append(observed,
         <<start, stale, early, event, IF visible THEN Height(Frontier') ELSE 0,
           reached, InitialHeight', el, oldHead',
           IF shown THEN Height(Applied') ELSE 0,
           IF shown THEN Height(Committed'.height) ELSE 0,
           IF shown THEN Height(c'.matched.height) ELSE 0,
           IF shown THEN reached ELSE 0,
           IF shown /\ Applied' >= 42 THEN Height(41) ELSE 0,
           IF visible THEN Height(record.parent) ELSE 0,
           IF visible /\ record.leaf.comet # <<>> THEN 1 ELSE 0,
           IF shown /\ c'.matched.pin > ParentCut.pin THEN 1 ELSE 0>>)

WriteSwitch ==
    /\ UNCHANGED <<vars,history,oldHead,online>>
    /\ CASE phase = "unwritten" ->
               /\ phase' = "write" /\ UNCHANGED <<written,sealed>> /\ SampleSwitch(1)
          [] phase = "write" ->
               /\ phase' = "confirm" /\ written' = TRUE /\ UNCHANGED sealed
               /\ SampleSwitch(2)
          [] phase = "confirm" ->
               /\ phase' = "start" /\ written /\ sealed' = TRUE /\ UNCHANGED written
               /\ SampleSwitch(3)
          [] OTHER -> FALSE

\* Authenticate the switch record. A preconfirmation above S gives way
\* to the first Etna block on the same EL.
ActivateSwitch ==
    /\ phase = "start" /\ InitialHeight = start+1
    /\ UNCHANGED <<cfg,p,chain,f,view,s,inbox,jobs,boot,w,history,written,sealed,observed>>
    /\ CompareRecord(c.final, Slot257(c.final)) /\ Matched'
    /\ online' = TRUE /\ oldHead' = 0 /\ phase' = "first"

Fill ==
    /\ online /\ phase \in {"first","second"}
    /\ PressureStep /\ Frontier' = Frontier /\ c'.final = c.final
    /\ UNCHANGED <<online,oldHead,written,sealed>>
    /\ IF Applied' > Applied /\ ~Within(Applied'+1,Committed')
       THEN /\ Matched'
            /\ phase' = IF phase = "first" THEN "submit" ELSE "done"
            /\ SampleSwitch(IF phase = "first" THEN 4 ELSE 8)
       ELSE UNCHANGED <<phase,observed>>

FirstLanding ==
    /\ phase = "submit" /\ ~Inherits /\ SubmitFresh(Applied)
    /\ UNCHANGED <<cfg,p,chain,f,view,s,boot,w,history,written,sealed,online,oldHead>>
    /\ phase' = "stop" /\ SampleSwitch(5)

\* The app and Comet stop together. A fresh trust check at restart
\* uses the then-finalized record. At S only the EL has a local block.
StopNode ==
    /\ phase = "stop" /\ online' = FALSE
    /\ UNCHANGED <<cfg,p,chain,f,view,s,inbox,jobs,boot,w,history,written,sealed,oldHead>>
    /\ c' = [c EXCEPT !.matched = Unmatched, !.waitedForRecord = FALSE]
    /\ phase' = "offline" /\ UNCHANGED observed

CheckOffline ==
    /\ phase = "offline"
    /\ UNCHANGED <<cfg,p,chain,f,view,s,inbox,jobs,boot,w,history,written,sealed,oldHead,online>>
    \* One extra finalized L1 block still reports S. A restart cannot
    \* show a fresh match by reusing the old pin at that same height.
    /\ IF early = 0 THEN FinalizeLanding ELSE c' = [c EXCEPT !.final.pin = @+1]
    /\ phase' = "restart" /\ SampleSwitch(6)

RestartNode ==
    /\ phase = "restart" /\ ~online /\ online' = TRUE
    /\ UNCHANGED <<cfg,p,chain,f,view,s,inbox,jobs,boot,w,history,written,sealed,oldHead>>
    /\ CompareRecord(c.final, Slot257(c.final)) /\ Matched'
    /\ IF early = 1 THEN /\ phase' = "pending" /\ SampleSwitch(7)
                     ELSE /\ phase' = "second" /\ UNCHANGED observed

ConfirmLanding ==
    /\ phase = "pending" /\ FinalizeLanding /\ phase' = "check"
    /\ UNCHANGED <<cfg,p,chain,f,view,s,inbox,jobs,boot,w,history,written,sealed,
                   oldHead,online,observed>>
RefreshNode ==
    /\ phase = "check"
    /\ UNCHANGED <<cfg,p,chain,f,view,s,inbox,jobs,boot,w,history,written,sealed,
                   oldHead,online,observed>>
    /\ ReadRecord /\ Matched' /\ phase' = "second"

SwitchNext ==
    /\ UNCHANGED <<start,stale,early>>
    /\ WriteSwitch \/ ActivateSwitch \/ Fill \/ FirstLanding \/ StopNode
       \/ CheckOffline \/ RestartNode \/ ConfirmLanding \/ RefreshNode
    /\ Exporting \/ \E log \in Logs :
         Len(observed') <= Len(log) /\ observed' = SubSeq(log,1,Len(observed'))

Events == <<1,2,3,4,5,6>> \o (IF early = 1 THEN <<7>> ELSE <<>>) \o <<8>>
HandoffOrder ==
    /\ SwitchOrigin
    /\ phase \in {"offline","restart"} => ~online /\ c.matched = Unmatched
    /\ phase \in {"pending","second"} => online /\ Matched
    /\ Exporting /\ phase \notin {"first","second","done"} => ENABLED SwitchNext
    /\ phase = "done" => Len(observed) = Len(Events) /\ Applied = 44
    /\ \A i \in DOMAIN observed :
         LET r == observed[i]
             e == Events[i]
             active == e \in {4,5,7,8}
             final == IF e = 8 \/ (e = 6 /\ early = 0) THEN start+2
                      ELSE IF e < 3 THEN 0 ELSE start
             height == IF e = 8 THEN start+4 ELSE IF e < 4 THEN start+stale ELSE start+2
         IN /\ r[4] = e
            /\ r[5] = (IF e = 1 THEN 0 ELSE IF e < 5 THEN start ELSE start+2)
            /\ r[6] = final /\ r[7] = (IF e < 3 THEN 0 ELSE start+1)
            /\ r[8] = height /\ r[9] = (IF e < 4 THEN stale ELSE 0)
            /\ SubSeq(r,10,14) = IF active THEN <<height,final,final,final,start+1>>
                                  ELSE <<0,0,0,0,0>>
            /\ r[15] = (IF e = 1 THEN 0 ELSE start)
            /\ r[16] = (IF e < 5 THEN 0 ELSE 1)
            /\ r[17] = (IF e < 7 THEN 0 ELSE 1)

Report ==
    IF phase = "done" /\ (Exporting \/ observed \in Logs)
    THEN PrintT("ETNA " \o ToString(observed))
    ELSE TRUE
=============================================================================
