---------------------------- MODULE UpgradeTrace ----------------------------
EXTENDS UpgradeSchedule, Sequences, TLC, TraceData
VARIABLES mode, history, slot, head, parent, reopened, refused

\* START-10.1-3e..5c. L1 inputs are seconds after block 65. The proxy
\* uses zero for no stop and the largest uint48 to cancel a ruleset.
\* In these histories 10000 represents the latter, beyond the last request.
Epoch == 1760000780
Never == 10000
Activation == Age + 24
Base == IF mode > 10 THEN mode - 10 ELSE mode
Calls ==
    LET first == Rules(0,1,Activation)
        stop == Stop(0,Activation)
    IN CASE Base = 1 -> <<first,Rules(24,1,Never)>>
         [] Base = 2 -> <<first,Rules(12,1,Never)>>
         [] Base = 3 -> <<stop,Stop(24,0)>>
         [] Base = 4 -> <<stop,Stop(12,0)>>
         [] Base = 5 -> <<stop,Stop(12,Activation+2)>>
         [] Base = 6 -> <<Rules(0,1,Age-1),[Stop(24,Activation) EXCEPT !.kind = 3]>>
         [] Base = 7 -> <<Stop(24,Activation),Stop(24,0)>>
         [] Base = 8 -> <<stop,Rules(12,1,Activation+2)>>
         [] Base = 9 -> <<first,Rules(12,1,Activation+2)>>
         [] Base = 10 -> <<first,Rules(12,2,Activation)>>

\* Slot 260 travels in the first anchor. The later blocks inherit it.
Pin == 666
AnchorTime == Epoch + (Pin - 65)*12
\* H=1 takes the genesis time at 64. The later BFT samples are inputs.
BftSample == IF head = 0 THEN Epoch - 12 ELSE parent + 2
CandidateTime ==
    LET t == IF parent + 1 >= BftSample THEN parent + 1 ELSE BftSample
    IN IF t >= AnchorTime THEN t ELSE AnchorTime
Done == refused \/ head = 9
NeedsReopen == mode > 10 /\ head = 6 /\ ~reopened

TraceInit ==
    /\ mode \in 1..20 /\ history = <<>> /\ slot = Empty
    /\ head = 0 /\ parent = 1760000000 /\ reopened = FALSE /\ refused = FALSE
WriteSchedule ==
    LET i == Len(history) + 1
        c == Calls[i]
        s == Write(slot,c)
    IN /\ slot' = s
       /\ history' = Append(history,<<mode,i,c.now,c.kind,c.rule,c.time,Status(slot,c),
                      s.active,s.following,s.at,s.stop,0,0,0,0,0,0,0,0,0,0>>)
       /\ UNCHANGED <<head,parent,reopened,refused>>
Reopen ==
    /\ reopened' = TRUE
    /\ history' = Append(history,<<mode,90,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,head,Pin,0>>)
    /\ UNCHANGED <<slot,head,parent,refused>>
Request ==
    LET h == head + 1
        t == CandidateTime
        result == Decision(slot,Epoch,parent,t)
    IN /\ refused' = (result # 1)
       /\ head' = IF refused' THEN head ELSE h
       /\ parent' = IF refused' THEN parent ELSE t
       \* For refusals, the finalization column records a separate,
       \* hypothetical cold request. No decision is inferred from a rejection.
       /\ history' = Append(history,<<mode,h+2,0,0,0,0,0,0,0,0,0,h,parent,t,
                         Selected(slot,Epoch,t),result,result,result,head',Pin,
                         IF result = 3 THEN 1 ELSE 0>>)
       /\ UNCHANGED <<slot,reopened>>
TraceNext ==
    /\ ~Done /\ UNCHANGED mode
    /\ IF Len(history) < 2 THEN WriteSchedule ELSE IF NeedsReopen THEN Reopen ELSE Request
    /\ Exporting \/ \E log \in Logs :
         Len(history') <= Len(log) /\ history' = SubSeq(log,1,Len(history'))

\* Independently specify the last permitted height and the two lock
\* decisions, including acceptance at minimum lead and refusal at equality.
ExpectedSlot ==
    CASE Base = 1 -> [Empty EXCEPT !.following = 1, !.at = 7224]
      [] Base = 2 -> [Empty EXCEPT !.following = 1, !.at = Never]
      [] Base \in {3,7} -> [Empty EXCEPT !.stop = 7224]
      [] Base \in {4,6} -> Empty
      [] Base = 5 -> [Empty EXCEPT !.stop = 7226]
      [] Base = 8 -> [active |-> 0, following |-> 1, at |-> 7226, stop |-> 7224]
      [] Base = 9 -> [Empty EXCEPT !.following = 1, !.at = 7226]
      [] Base = 10 -> [Empty EXCEPT !.following = 2, !.at = 7224]
LastAllowed ==
    CASE Base \in {1,10} -> 6
      [] Base \in {3,7,8,9} -> 7
      [] Base = 5 -> 8
      [] OTHER -> 9
SecondStatus ==
    CASE Base = 1 -> 2 [] Base \in {3,7} -> 3 [] Base = 6 -> 5 [] OTHER -> 1
Timing ==
    /\ Len(history) >= 1 => history[1][7] = (IF Base = 6 THEN 4 ELSE 1)
    /\ Len(history) >= 2 => (history[2][7] = SecondStatus /\ slot = ExpectedSlot)
    /\ head <= LastAllowed
    /\ head > 0 => parent = 1760007992 + 2*(head - 1)
    /\ Done => head = LastAllowed /\ reopened = (mode > 10)
    /\ refused =>
        /\ LastAllowed < 9
        /\ history[Len(history)][18] = (IF Base \in {1,9,10} THEN 2 ELSE 3)
Report ==
    IF Done /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history)) ELSE TRUE
=============================================================================
