------------------------ MODULE AncestorTrace ------------------------
EXTENDS Etna, TLC, TraceData
VARIABLES history, mode, sampled, prepared

\* Mode chooses only the initial L1 view and actions. Both views use
\* the same import and decision history. A single poll runs between
\* commits and produces a single status sample.
InputsForMode ==
    CASE mode = 8  -> <<1,3,2,3,2,3,2,3,2,3>>
      [] mode = 9  -> <<1,2,2,4,2,3,2,3>>
      [] mode = 10 -> <<1,2,2,2,2,4,3>>
      [] mode = 11 -> <<1,2,2,3,5,4,2,3,2,3>>
      [] mode = 12 -> <<1,2,2,3,2,2,5,4,3>>
      [] mode = 13 -> <<1,2,2,3,5,2,2,3>>
      [] mode = 14 -> <<1,2,2,3,5,3,2,2,3>>
      [] mode = 15 -> <<1,2,2,3,5,6,7,8,3,2,2,3>>
      [] mode = 16 -> <<1,2,2,3,5,4,6,3,2,2,3>>
      [] mode = 17 -> <<1,6,3,2,2,3,5,3,2,2,3>>
      [] mode = 18 -> <<1,2,2,3,5,6,2,2,7,8,3>>
      [] mode = 19 -> <<1,2,2,3,6,5,7,8,4,2,2,3>>
      [] mode = 20 -> <<1,3,2,5,3,2,2,2,3>>
      [] mode = 21 -> <<1,2,2,2,2,3,5,3>>
      [] mode = 22 -> <<1,2,2,4,5,3,2,2,3>>
      [] mode = 23 -> <<1,2,2,2,2,4,5,4,3>>
      [] mode = 24 -> <<1,2,2,2,2,3,6,5,7,8,3>>
      [] mode = 25 -> <<1,2,5,2,2,2,3>>
      [] mode = 26 -> <<1,2,2,9,3,2,2,3>>
      [] mode = 27 -> <<1,9,2,2,9,2,2,3>>
      [] mode = 28 -> <<1,2,2,3,9,3,2,2,3>>
      [] mode = 29 -> <<1,2,2,2,2,4,9,3>>
      [] mode = 30 -> <<1,2,2,2,2,3,9,7,8,3>>
      [] mode = 31 -> <<1,2,2,2,2,9,9,3>>
      [] mode = 32 -> <<1,2,2,9,4,9,3,2,2,3>>
      [] mode = 33 -> <<1,2,2,2,2,3,9,7,8,9,7,8,3>>
      [] mode = 34 -> <<1,10,3,2,2,2,2,3>>
      [] mode = 35 -> <<1,2,2,10,9,3,2,2,3>>
      [] mode = 36 -> <<1,3,11,3,2,2,3,2,2,3>>
      [] mode = 37 -> <<1,2,4,11,2,3,2,2,3>>
      [] mode = 38 -> <<1,2,2,3,11,3,5,2,2,3>>
      [] mode = 39 -> <<1,2,2,3,2,5,11,3,2,3>>
      [] mode = 40 -> <<1,2,2,2,2,3,11,3>>
      [] mode = 41 -> <<1,2,2,3,6,5,11,3,2,2,3>>
      [] mode = 42 -> <<1,2,2,2,2,3,5,3,11,4,3>>
      [] mode = 43 -> <<1,3,2,5,11,3,2,2,2,3>>
      [] mode = 44 -> <<1,2,2,2,2,4,11,3>>
      [] mode = 45 -> <<1,3,2,2,3,6,5,11,3,2,2,3>>
      [] mode = 46 -> <<1,3,2,2,3,2,5,11,3,2,3>>
      [] mode = 47 -> <<1,3,2,2,2,2,3,11,3>>
      [] mode = 48 -> <<1,3,11,3,2,11,3,2,3,2,2,3>>
      [] mode = 49 -> <<1,3,11,3,11,3,2,2,3,2,2,3>>
      [] mode = 50 -> <<1,3,2,2,3,11,3,6,5,11,3,2,2,3>>
      [] mode = 51 -> <<1,3,2,2,3,11,3,2,5,11,3,2,3>>
      [] mode = 52 -> <<1,2,2,2,2,3,11,4,11,3>>
      [] mode = 53 -> <<1,2,2,2,2,3,11,11,3>>
      [] mode = 54 -> <<1,12,2,2,3,2,2,3>>
      [] mode = 55 -> <<1,2,2,12,3,2,2,3>>
      [] mode = 56 -> <<1,2,2,2,2,13,3>>
      [] mode = 57 -> <<1,2,2,2,2,12,3>>
      [] mode = 58 -> <<1,2,2,4,12,2,3,2,3>>
      [] mode = 59 -> <<1,2,2,4,12,11,3,2,2,3>>
      [] mode = 60 -> <<1,2,2,2,2,4,13,3>>
      [] mode = 61 -> <<1,3,2,2,11,12,3,2,2,3>>
      [] mode = 62 -> <<1,3,11,3,2,2,3,5,2,2,6,6,3>>
      [] mode = 63 -> <<1,2,2,11,3,5,2,2,6,7,8,6,7,8,4,3>>
      [] mode = 64 -> <<1,3,11,3,11,3,2,11,3,2,3,5,11,3,2,2,3>>
      [] mode = 65 -> <<1,2,2,2,2,3,11,11,11,3,5,3>>
      [] mode = 66 -> <<1,3,2,2,11,3,5,2,2,6,6,11,3>>
      [] mode = 67 -> <<1,3,14,3,15,14,3,15,14,3,15,14,3,15,3>>
      [] mode = 68 -> <<1,3,2,14,3,15,3,5,2,2,3>>
      [] mode = 69 -> <<1,3,2,2,3,2,14,5,3,15,3>>
      [] mode = 70 -> <<1,3,2,14,5,3,15,2,2,3>>
      [] mode = 71 -> <<1,3,2,2,2,14,5,3,15,3>>
      [] mode = 72 -> <<1,3,2,2,3,2,14,5,4,15,3>>
      [] mode = 73 -> <<1,2,2,2,14,4,3,15,3>>
      [] mode = 74 -> <<1,2,2,2,14,15,3>>
      [] mode = 75 -> <<1,3,2,2,3,2,14,5,6,3,15,3>>
      [] mode = 76 -> <<1,2,2,2,14,12,3,15,3>>
      [] mode = 77 -> <<1,3,14,11,2,3,2,3,2,2,3>>
      [] mode = 78 -> <<1,3,2,14,3,11,2,3,5,2,2,3>>
      [] mode = 79 -> <<1,3,2,2,3,14,5,11,2,3,2,3>>
      [] mode = 80 -> <<1,3,2,2,3,2,14,5,3,11,2,3>>
      [] mode = 81 -> <<1,3,2,11,3,2,3,2,2,3>>
      [] mode = 82 -> <<1,3,2,2,3,11,3,5,2,2,3>>
      [] mode = 83 -> <<1,3,2,2,3,2,5,11,3,2,3>>
      [] mode = 84 -> <<1,3,2,2,3,2,2,5,3,11,3>>
      [] mode = 85 -> <<1,3,2,6,3,2,3,5,4,6,3,2,2,3>>
      [] mode = 86 -> <<1,3,2,2,3,6,5,11,6,3,2,2,3>>
StartAtTip == mode \in 8..10 \cup 26..37 \cup {40,44,47,48,49,52,53,67,73,74,77,81}
Relative(h) == IF h = 0 THEN 0 ELSE h - InitialStart
Sample(step) ==
    \* Phase is the observed ABCI result. Session coverage is a separate check.
    LET phase == IF WorkerReady' THEN 2 ELSE IF TrustTarget' = Unmatched THEN 0 ELSE 1
    IN history' = Append(history,
          <<mode, step, Relative(Applied'), Relative(boot'.root.height - 2),
            Relative(boot'.root.height), phase, Relative(TrustTarget'.height),
            IF boot'.record = EmptyRecord THEN 0 ELSE 1, TrustTarget'.pin,
            Relative(boot'.published)>>)
Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit ==
    /\ Init /\ JoinRefresh /\ mode \in 8..86 /\ sampled = Unmatched /\ prepared = 0
    /\ cfg.base = IF mode \in 20..25 \cup {42,57,60,71} THEN 41 ELSE 39
    /\ history = <<>> /\ Compatible

ApplyBlock == FirstBlock \/ SecondBlock \/ CatchUp

\* The trace alone remembers a successful FinalizeBlock awaiting Commit.
\* Until Commit, /status, Info and the durable app still expose Applied.
\* Polls and L1 changes can run in this interval. A reopen discards
\* this observation even when the EL already holds the next block.
SplitBlock(step) ==
    /\ sampled = Unmatched /\ UNCHANGED sampled
    /\ \/ /\ step = 14 /\ prepared = 0 /\ ENABLED (Next /\ ApplyBlock)
          /\ UNCHANGED vars /\ prepared' = Applied + 1
       \/ /\ step = 15 /\ prepared = Applied + 1
          /\ Next /\ ApplyBlock /\ Applied' = prepared /\ prepared' = 0
       \/ /\ step = 11 /\ Next /\ ResumeJoin /\ prepared' = 0
    /\ Sample(step)

\* Step 4 withholds the record after proving the target. Step 6 withholds
\* the finalized height itself. Step 7 samples the paused worker just before
\* the deadline. At step 8 only the timer expires. Step 9 returns pin
\* 100 after 101 has finalized. Step 10 returns the genesis checkpoint.
\* Step 11 replaces the ABCI process over the installed stores.
Drive(step) ==
    \/ step = 7 /\ boot.paused /\ UNCHANGED vars /\ Sample(step)
    \/ /\ Next
       /\ \/ step = 1 /\ StartAtTip /\ FinalizeLanding /\ UNCHANGED history
          \/ step = 1 /\ (StartAtTip <=> c.final.pin = 101) /\ Start /\ Sample(step)
          \/ step \in {2,11,14} /\ prepared = 0
             /\ (InspectStores \/ VerifyOffline \/ SaveStore) /\ UNCHANGED history
          \/ step = 2 /\ prepared = 0 /\ ApplyBlock /\ Sample(step)
          \/ step = 3 /\ PollTarget /\ boot'.record # EmptyRecord /\ Sample(step)
          \/ step = 4 /\ PollTarget /\ boot'.record = EmptyRecord /\ Sample(step)
          \/ step = 5 /\ FinalizeLanding /\ Sample(step)
          \* The worker samples each retry at its next request. Mode 63
          \* separately exposes the instants before and at the deadline.
          \/ mode \in {62,66,75} /\ step \in {3,6} /\ RetryTime /\ UNCHANGED history
          \/ step = 6 /\ MissFinality /\ Sample(step)
          \/ step = 8 /\ RetryTime /\ Sample(step)
          \/ /\ step = 9 /\ PollEarlier
             /\ boot.observed.pin > ParentCut.pin \/ boot'.record # EmptyRecord
             /\ Sample(step)
          \/ step = 10 /\ PollOrigin /\ Sample(step)

\* A poll selects an L1 block before requesting its proofs. Project that
\* poll onto two steps of the same protocol. Finality advances first,
\* then the app publishes the result at the selected block. No other
\* ABCI request can run between those steps. Step 13 lacks the record.
DuringPoll(step) ==
    /\ Next /\ UNCHANGED <<p,chain,f,view,s,inbox,jobs,w>>
    /\ IF sampled = Unmatched
       THEN /\ c.final = ParentCut /\ ~boot.paused /\ boot.record = EmptyRecord
            /\ sampled' = c.final /\ FinalizeLanding /\ UNCHANGED history
       ELSE /\ c.final = c.included /\ PollAt(sampled)
            /\ (boot'.record = EmptyRecord) <=> (step = 13)
            /\ sampled' = Unmatched /\ Sample(step)

TraceNext ==
    /\ UNCHANGED mode
    /\ \/ /\ sampled = Unmatched /\ prepared = 0 /\ Next /\ FinishJoin
          /\ UNCHANGED <<history,sampled,prepared>>
       \/ /\ Len(history) < Len(InputsForMode)
          /\ LET step == InputsForMode[Len(history) + 1]
             IN \/ SplitBlock(step)
                \/ /\ UNCHANGED prepared
                   /\ IF step \in {12,13} THEN DuringPoll(step)
                      ELSE sampled = Unmatched /\ UNCHANGED sampled /\ Drive(step)
    /\ Compatible'
Report ==
    IF s.phase = "full" /\ prepared = 0 /\ sampled = Unmatched /\ Trusted /\ Len(history) = Len(InputsForMode)
       /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
=========================================================================
