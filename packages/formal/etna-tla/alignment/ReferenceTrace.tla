-------------------------- MODULE ReferenceTrace --------------------------
EXTENDS PressureSteps
VARIABLES age, delay, rival, shortGas, phase, head, ticket, observed
referenceVars == <<vars,history,age,delay,rival,shortGas,phase,head,ticket,observed>>
Bit(b) == IF b THEN 1 ELSE 0
First == observed = <<>>
AgeAtCheck == head - ticket.ref
Readable(a) == a \in 1..8191
Remote(a) == a > 256
Sendable(a) == a > 0 /\ a < 8191
ClientReads(a) == Bit(Sendable(a) /\ Remote(a))
\* Independent masks for numbered block requests and history calls.
\* The low bit samples before sending. The high bit samples after failure.
ReadPhases(a,b) ==
    [numbered |-> Bit(Sendable(a)) + 2*Bit(Sendable(b)),
     remote |-> ClientReads(a) + 2*ClientReads(b)]
EmptyJob == [packet |-> <<>>, ref |-> 0, fresh |-> FALSE]

\* Reference age at first proof return, extra blocks after the quote and
\* the rival's target while proving. An omitted send has no quote to delay.
ReferenceInit ==
    /\ WindowInit([ProofWindow EXCEPT !.limit = 4])
    /\ age \in {255,256,257,8189,8190,8191,8192} /\ rival \in {0,2,4}
    /\ delay \in IF age <= 8190 /\ rival < 4 THEN 0..1 ELSE {0}
    /\ shortGas \in IF age = 255 /\ delay = 1 THEN BOOLEAN ELSE {FALSE}
    /\ phase = "fill" /\ head = 104 /\ ticket = EmptyJob /\ observed = <<>>

\* Complete the four decided blocks before the first request. Neither the
\* validator's view nor L1 finality has to advance to settle this range.
Fill ==
    /\ phase = "fill" /\ PressureStep /\ Frontier' = Frontier
    /\ phase' = IF Applied' = 44 THEN "build" ELSE "fill"
    /\ UNCHANGED <<head,ticket,observed>>

\* The local Anvil reports head minus two as finalized. Updating the
\* statement-bound mock verifier consumes one block even on a rebuild.
Build ==
    /\ phase = "build" /\ Frontier < Applied
    /\ ticket' = [packet |-> Packet(Frontier,Applied), ref |-> head-2, fresh |-> TRUE]
    /\ phase' = "proving" /\ UNCHANGED <<vars,history,head,observed>>

Prove ==
    /\ phase = "proving"
    /\ IF First /\ rival > 0
       THEN LET other == Packet(40,40+rival)
            IN /\ VerdictAtL1(other,other,TRUE) = "ok"
               /\ SettleAtPin(other.tip,head+2)
       ELSE UNCHANGED <<inbox,c>>
    /\ head' = IF First THEN ticket.ref+age ELSE head+1
    /\ phase' = "check"
    /\ UNCHANGED <<cfg,p,chain,f,view,s,jobs,boot,w,history,ticket,observed>>

\* The sample is one completed Runner::step. A failed receipt still
\* consumes a submission. Only the recorded frontier determines the link.
Sample(checked,reads,mined,lookups,receipt,result) ==
    LET active == result # 1
        sends == Bit(receipt # 0)
    IN observed' = Append(observed,
       <<age,delay,rival,Len(observed)+1,
         IF active THEN ticket.packet.parent.height-40 ELSE 0,
         IF active THEN ticket.packet.tip.height-40 ELSE 0,
         Bit(active /\ ticket.fresh),checked,reads.remote,sends,sends,mined,lookups,
         receipt,result,Frontier'-40,inbox'.records[Frontier'].parent-40,reads.numbered>>)

Recheck ==
    /\ phase = "check" /\ UNCHANGED <<vars,history,head>>
    /\ LET current == Frontier < ticket.packet.tip.height
       IN IF current /\ Sendable(AgeAtCheck)
          THEN /\ phase' = "quoted" /\ UNCHANGED <<ticket,observed>>
          ELSE /\ phase' = "build" /\ ticket' = EmptyJob
               /\ Sample(AgeAtCheck,ReadPhases(IF current THEN AgeAtCheck ELSE 0,0),0,0,0,2)

\* A quote for the next block can precede a change of lookup path.
\* When it does, let either gas outcome occur. The second estimate is
\* for the new path. An expired reference fails before a history call.
Mine ==
    /\ phase = "quoted"
    /\ LET quoted == AgeAtCheck+1
           mined == quoted + (IF First THEN delay ELSE 0)
           expired == ~Readable(mined)
           exhausted == shortGas /\ ~Remote(quoted) /\ Remote(mined)
           failed == expired \/ exhausted
           retry == failed /\ Sendable(mined)
           reads == ReadPhases(AgeAtCheck,IF failed THEN mined ELSE 0)
       IN /\ head' = ticket.ref+mined
          /\ VerdictAtL1(ticket.packet,ticket.packet,TRUE) = "ok"
          /\ IF failed THEN UNCHANGED <<c,inbox>> ELSE SettleAtPin(ticket.packet.tip,head')
          /\ ticket' = IF retry THEN [ticket EXCEPT !.fresh = FALSE] ELSE EmptyJob
          /\ phase' = IF retry THEN "check" ELSE "build"
          /\ Sample(AgeAtCheck,reads,mined,Bit(~expired /\ Remote(mined)),
                    CASE expired -> 2 [] exhausted -> 3 [] OTHER -> 1,
                    CASE retry -> 4 [] failed -> 2 [] OTHER -> 3)
    /\ UNCHANGED <<cfg,p,chain,f,view,s,jobs,boot,w,history>>

Idle ==
    /\ phase = "build" /\ Frontier = Applied
    /\ UNCHANGED <<vars,history,ticket,head>>
    /\ phase' = "done" /\ Sample(0,ReadPhases(0,0),0,0,0,1)

ReferenceNext ==
    /\ UNCHANGED <<age,delay,rival,shortGas>>
    /\ Fill \/ Build \/ Prove \/ Recheck \/ Mine \/ Idle
    /\ Exporting \/ \E log \in Logs :
         Len(observed') <= Len(log) /\ observed' = SubSeq(log,1,Len(observed'))

\* Independent checks on the complete polls, including an empty final poll.
\* A surviving proof still starts at zero even if a prefix is now settled.
ReferencePoll(i) ==
    LET row == observed[i]
        idle == row[15] = 1
        reuse == i > 1 /\ observed[i-1][14] = 3
        a == IF i = 1 THEN age ELSE IF reuse THEN 257 ELSE 3
        submitted == ~idle /\ rival # 4 /\ a <= 8190
        at == IF submitted THEN a+1+(IF i = 1 THEN delay ELSE 0) ELSE 0
        receipt == CASE ~submitted -> 0 [] at = 8192 -> 2
                     [] shortGas /\ i = 1 -> 3 [] OTHER -> 1
        tip == IF idle \/ receipt = 1 THEN 4 ELSE rival
    IN /\ idle = (i > 1 /\ observed[i-1][16] = 4)
       /\ row[5] = IF i = 1 \/ idle \/ reuse THEN 0 ELSE rival
       /\ row[6] = IF idle THEN 0 ELSE 4
       /\ row[7] = Bit(~idle /\ ~reuse)
       /\ row[8] = IF idle THEN 0 ELSE a
       /\ row[9] = Bit(submitted /\ a >= 257) + 2*Bit(receipt = 3)
       /\ SubSeq(row,10,11) = <<Bit(submitted),Bit(submitted)>>
       /\ SubSeq(row,12,14) = <<at,Bit(at \in 257..8191),receipt>>
       /\ row[15] = CASE idle -> 1 [] receipt = 1 -> 3 [] receipt = 3 -> 4 [] OTHER -> 2
       /\ row[16] = tip /\ row[17] = IF tip = 4 /\ rival = 2 THEN 2 ELSE 0
       /\ row[18] = Bit(submitted) + 2*Bit(receipt = 3)

ReferenceOrder ==
    /\ SwitchOrigin /\ Len(observed) <= 3
    /\ \A i \in DOMAIN observed : ReferencePoll(i)
    /\ phase = "quoted" => Frontier \in {40,42} /\ AgeAtCheck \in 1..8190
    /\ phase \in {"check","quoted"} =>
         LET retry == ~First /\ observed[1][14] = 3
             initial == First \/ retry
         IN /\ ticket.packet = Packet(IF initial THEN 40 ELSE 40+rival,44)
            /\ ticket.ref = (IF initial THEN 102 ELSE head-3)
            /\ ticket.fresh = ~retry
            /\ AgeAtCheck = (IF First THEN age ELSE IF retry THEN 257 ELSE 3)
    /\ phase = "done" =>
         /\ Frontier = 44 /\ ticket = EmptyJob
         /\ observed[Len(observed)][15] = 1

ReferenceSpec == ReferenceInit /\ [][ReferenceNext]_referenceVars /\ WF_referenceVars(ReferenceNext)
ReferenceProgress == (Exporting /\ phase = "fill") ~> (phase = "done")
Report ==
    IF phase = "done" /\ (Exporting \/ observed \in Logs)
    THEN PrintT("ETNA " \o ToString(observed)) ELSE TRUE
============================================================================
