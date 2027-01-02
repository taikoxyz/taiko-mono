---------------------- MODULE RecoveryBranchTrace ----------------------
EXTENDS RecoveryViewsTrace

\* Run the L1 part of the return fixture before the second landing
\* reaches the live peers. Only its chain, slot actions and Inbox are
\* used here. The offline peer's read and launch state are irrelevant.
VARIABLES chain, event, journal
L1 == INSTANCE RecoveryReturnTrace WITH
    replace <- staged, phase <- event, readAt <- 0, target <- 8, trusted <- 8, starts <- <<>>
branchVars == <<vars,chain,event,journal>>
BranchInit ==
    /\ Init
    /\ chain = <<"base","config9">> /\ event = "follow" /\ journal = <<>>

\* A single timeline. Column 4 numbers all samples, column 5 selects a
\* joint L1 observation and column 6 keeps the original peer step. L1
\* fields on ordinary peer samples are empty. Map the 8 -> 9 landing in
\* the offline fixture to 5 -> 6 without borrowing any of its peer state.
PeerSample(r,k) ==
    Input \o <<k,0,r[4],0,0,0,0,0,0>> \o SubSeq(r,5,20)
JointSample(r,k) ==
    Input \o <<k,1,Step,L1!Latest,L1!Final,L1!First,L1!Receipt,L1!Pending-3,L1!Checkpoint-3>>
          \o SubSeq(r,5,20)

\* With two peers at 4 the first samples see a stalled height 9.
\* Release B to the last finalized pin at 5, before mining the block
\* that finalizes 6. A remains at 4 throughout.
Waiting == phase = "move" /\ Step \in 2..(1+laggers)
ReleaseB == laggers = 2 /\ Step = 2 /\ event = "mine" /\ L1!Latest = 4+staged
Ready == event = "follow" /\ L1!Checkpoint = 9
L1Step ==
    /\ Waiting /\ ~ReleaseB /\ UNCHANGED vars
    /\ CASE event = "mine" -> L1!Mine /\ UNCHANGED journal
         [] event = "replace" -> L1!Replace /\ UNCHANGED journal
         [] OTHER ->
             /\ ~Ready /\ UNCHANGED chain
             /\ journal' = Append(journal, JointSample(rows[2], Len(journal)))
             /\ event' = IF staged = 1 /\ L1!Latest = 3 /\ L1!First = 1
                         THEN "replace" ELSE "mine"

\* Once the landing is final the ordinary view machine reads and
\* applies it. Its next sample now also closes the L1 observation loop.
PeerStep ==
    /\ ~Waiting \/ Ready \/ ReleaseB
    /\ UNCHANGED <<chain,event>>
    /\ IF phase = "sample"
       THEN /\ UNCHANGED Input /\ Capture
            /\ LET r == rows'[Step+1]
                   before == IF Step = 1+laggers
                             THEN Append(journal,JointSample(r,Len(journal)))
                             ELSE journal
               IN journal' = Append(before,PeerSample(r,Len(before)))
       ELSE /\ Next /\ UNCHANGED journal

BranchNext ==
    /\ L1Step \/ PeerStep
    /\ Exporting \/ journal' = journal \/ \E log \in Logs :
          Len(journal') <= Len(log) /\ journal' = SubSeq(log,1,Len(journal'))

\* Use both independent boundary references. In a replacement the
\* offline experiment also samples its launch at offset five. Skip
\* that duplicate because A is still live at the finality boundary.
SlotCount == 4+2*staged
Expected(k) ==
    IF k \in 2..SlotCount \/ k = SlotCount+laggers
    THEN LET atEnd == k = SlotCount+laggers
             s == IF atEnd THEN SlotCount-1 ELSE k-2
             l == L1!Observation(IF s = 5 THEN 6 ELSE s)
             i == IF atEnd THEN 1+laggers ELSE 2
             v == Observation(IF atEnd THEN i ELSE 1)
         IN Input \o <<k,1,i>> \o SubSeq(l,3,6) \o <<l[7]-3,l[8]-3>> \o SubSeq(v,5,20)
    ELSE LET i == CASE k < 2 -> k
                    [] laggers = 2 /\ k = SlotCount+1 -> 2
                    [] OTHER -> k-SlotCount
         IN Input \o <<k,0,i,0,0,0,0,0,0>> \o SubSeq(Observation(i),5,20)
BranchOrder ==
    /\ ViewsOrder
    /\ Step \in 2..(1+laggers) => checkpoint <= L1!Checkpoint-3
    /\ Step > 1+laggers => L1!Inbox(3)-3 = 6-staged
    \* The final slot and the drained peer sample can arrive together.
    /\ \A i \in DOMAIN journal : journal[i] = Expected(i-1)
    /\ phase = "done" => Len(journal) = Step + SlotCount
BranchSpec == BranchInit /\ [][BranchNext]_branchVars /\ WF_branchVars(BranchNext)
BranchProgress ==
    /\ [][L1!Final' >= L1!Final /\ SubSeq(chain',1,L1!Final) = SubSeq(chain,1,L1!Final)
           /\ checkpoint' >= checkpoint /\ app[A]' >= app[A]]_branchVars
    /\ ((Exporting /\ journal = <<>>) ~> (phase = "done" /\ Tip = 12))
BranchReport ==
    IF phase = "done" /\ (Exporting \/ journal \in Logs)
    THEN PrintT("ETNA " \o ToString(journal)) ELSE TRUE
==========================================================================
