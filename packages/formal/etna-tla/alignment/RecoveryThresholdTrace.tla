------------------- MODULE RecoveryThresholdTrace -------------------
EXTENDS Naturals, Sequences, TLC, TraceData

\* Same four keys throughout. The retained G0 registrations select the
\* weighted candidate at H6. Begin at H8 with checkpoint 4 and U = 4.
\* L1 offsets are relative to the initial finalized pin. At offset 3 the
\* owner changes the minimum in X, which can be replaced by an empty Y.
VARIABLES mode, replace, phase, head, first, checkpoint, delayed, view, online,
          tip, stored, app, anchor, signing, active, queued, reason, yes, rows
Inputs == <<mode,replace>>
l1 == <<head,first,checkpoint>>
local == <<delayed,view,online,stored,app>>
chain == <<tip,anchor,signing,active,queued,reason,yes>>
vars == <<Inputs,phase,l1,local,chain,rows>>
Flag(b) == IF b THEN 1 ELSE 0
Final == head - 2
Pending == IF first = 1 THEN mode ELSE 0
Settled == IF Final >= 3 THEN Pending ELSE 0
\* 0 denotes the unchanged minimum equal to the total. 1 lowers it by
\* one base unit, 2 raises it by one and 3 forces fallback. Only the
\* ordering relative to the total matters for this valid snapshot.
BelowMinimum == Settled = 2
Reason == IF Settled = 3 THEN 2 ELSE Flag(BelowMinimum)
Goal == IF delayed THEN 6 ELSE checkpoint
Step == Len(rows)

\* signing, active and queued select the powers at tip, tip+1 and tip+2.
\* C and D together have 5/7 in the candidate, 2/4 in fallback. A and B
\* have one unit each. B follows until stopped, A can poll independently.
ReadyA == view + 4 > tip /\ app = tip
Power == (IF active = 1 THEN 2 ELSE 5) + Flag(ReadyA) + Flag(online)
Total == IF active = 1 THEN 4 ELSE 7
CanDecide == tip < checkpoint+4 /\ 3 * Power > 2 * Total

Init ==
    /\ mode \in 1..3 /\ replace \in {0,1}
    /\ Exporting \/ Inputs \in {SubSeq(s[1],1,2) : s \in Logs}
    /\ phase = "follow" /\ head = 2 /\ first = 0 /\ checkpoint = 4
    /\ delayed = FALSE /\ view = 4 /\ online = TRUE /\ tip = 8 /\ stored = 8 /\ app = 8
    /\ anchor = 0 /\ signing = 0 /\ active = 0 /\ queued = 0 /\ reason = 0 /\ yes = 0 /\ rows = <<>>

Decide ==
    /\ CanDecide /\ tip' = tip+1
    /\ anchor' = Settled /\ signing' = active /\ active' = queued /\ queued' = Flag(Reason # 0) /\ reason' = Reason
    /\ yes' = IF tip = 10 THEN 12 + Flag(ReadyA) ELSE yes
    /\ UNCHANGED <<phase,l1,local,rows>>
Poll ==
    /\ view < Goal /\ view' = Goal
    /\ UNCHANGED <<phase,l1,delayed,online,stored,app,chain,rows>>
Store ==
    /\ stored < tip /\ app = stored /\ stored' = stored+1
    /\ UNCHANGED <<phase,l1,delayed,view,online,app,chain,rows>>
Apply ==
    /\ app < stored /\ app < view+4 /\ app' = app+1
    /\ UNCHANGED <<phase,l1,delayed,view,online,stored,chain,rows>>
Observe ==
    /\ ~CanDecide /\ view = Goal /\ stored = tip /\ (app = stored \/ app = view+4)
    /\ rows' = Append(rows,<<mode,replace,Step,head,Final,first,Pending,Settled,
                             checkpoint,view,Flag(online),tip,app,stored,anchor,
                             signing,active,queued,reason,yes>>)
    /\ phase' = CASE first = 0 -> "write"
                  [] head = 3 /\ first = 1 /\ replace = 1 -> "swap"
                  [] delayed -> "release"
                  [] checkpoint = 8 -> "done"
                  [] OTHER -> "land"
    /\ UNCHANGED <<l1,local,chain>>

\* Each advance uses one verifier fixture update, one landing and two
\* successor blocks to put the landing at the finalized tag.
Land ==
    /\ head' = head+4 /\ checkpoint' = checkpoint+1
    /\ delayed' = (checkpoint = 6) /\ online' = (checkpoint < 6)
    /\ UNCHANGED <<first,view,stored,app,chain,rows>>
Next ==
    /\ UNCHANGED Inputs
    /\ CASE phase = "follow" -> Decide \/ Poll \/ Store \/ Apply \/ Observe
         [] phase = "write" -> /\ head' = head+1 /\ first' = 1 /\ phase' = "follow"
                               /\ UNCHANGED <<checkpoint,local,chain,rows>>
         [] phase = "swap" -> /\ Final < 3 /\ first' = 2 /\ phase' = "follow"
                              /\ UNCHANGED <<head,checkpoint,local,chain,rows>>
         [] phase = "land" -> Land /\ phase' = "follow"
         [] phase = "release" -> /\ delayed' = FALSE /\ phase' = "follow"
                                 /\ UNCHANGED <<l1,view,online,stored,app,chain,rows>>
         [] OTHER -> FALSE
    /\ Exporting \/ rows' = rows \/ \E log \in Logs :
         Len(rows') <= Len(log) /\ rows' = SubSeq(log,1,Len(rows'))

\* A schedule-only reference. With a retained increase H9 anchors the new
\* minimum, H10 is still weighted and H11 needs A. Otherwise A can store
\* the H11 decision before its application can follow.
Expected(k) ==
    LET j == IF k < 2 THEN k ELSE k-replace
        slot == IF k = 0 THEN 0 ELSE IF k = 1 THEN 1 ELSE 1+replace
        c == CASE j < 2 -> 4 [] j = 5 -> 7 [] j = 6 -> 8 [] OTHER -> j+3
        h == IF k = 0 THEN 2 ELSE 3 + 4*(c-4)
        a == IF j = 4 THEN 6 ELSE c
        change == IF replace = 0 /\ c >= 5 THEN mode ELSE 0
        fallback == change \in {2,3}
        t == IF j = 4 /\ fallback THEN 10 ELSE c+4
        voters == IF t < 11 THEN 0 ELSE IF fallback THEN 13 ELSE 12
    IN <<mode,replace,k,h,h-2,slot,IF slot = 1 THEN mode ELSE 0,change,
         c,a,Flag(c < 7),t,a+4,t,change,Flag(fallback /\ t >= 11),
         Flag(fallback /\ t >= 10),Flag(fallback),IF fallback THEN mode-1 ELSE 0,voters>>
Switch == mode # 1 /\ replace = 0
ThresholdOrder ==
    /\ Settled = IF replace = 0 /\ head >= 5 THEN mode ELSE 0
    /\ view <= checkpoint /\ app <= view+4 /\ app <= stored /\ stored <= tip
    /\ tip <= checkpoint+4 /\ (online <=> checkpoint < 7)
    /\ anchor = IF tip >= 9 /\ replace = 0 THEN mode ELSE 0
    /\ queued = Flag(tip >= 9 /\ Switch) /\ active = Flag(tip >= 10 /\ Switch)
    /\ signing = Flag(tip >= 11 /\ Switch)
    /\ reason = IF queued = 1 THEN mode-1 ELSE 0
    /\ (tip >= 11 => (IF Switch THEN yes = 13 /\ view >= 7 ELSE yes = 12))
    /\ Step > 0 => rows[Step] = Expected(Step-1)
ThresholdSpec == Init /\ [][Next]_vars /\ WF_vars(Next)
ThresholdProgress ==
    /\ [][Final' >= Final /\ (Final >= 3 => first' = first)
           /\ tip' >= tip /\ app' >= app /\ view' >= view]_vars
    /\ ((Exporting /\ Step = 0) ~> (phase = "done" /\ Step = 7+replace /\ app = 12))
ThresholdReport ==
    IF phase = "done" /\ (Exporting \/ rows \in Logs)
    THEN PrintT("ETNA " \o ToString(rows)) ELSE TRUE
=============================================================================
