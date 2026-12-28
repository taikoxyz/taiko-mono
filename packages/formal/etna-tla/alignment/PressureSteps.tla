------------------------- MODULE PressureSteps -------------------------
EXTENDS Etna, TLC, TraceData
VARIABLE history

\* One local app, starting at 41 with a parent checkpoint at 40.
Mode == IF cfg.limit = 1 THEN 11 ELSE IF cfg.xHeight = 40 THEN 12 ELSE 13
Committed == IF Applied = 41 THEN ParentCut ELSE c.cuts[Applied - 41]
\* X moves to 101 even when it repeats the parent's checkpoint.
AnchorNumber == IF Applied > 41 /\ Committed = ParentCut THEN Target.number ELSE Committed.pin

\* Probe the next height on the inherited anchor and with a fresh proposal.
\* These probes do not vote. An actual change of cut still requires Adopt.
Inherits == Within(Applied + 1, Committed)
Refresh == ENABLED Adopt /\ Within(Applied + 1, c.final)
Probe ==
    CASE Applied = 44 -> <<4, 0>>
      [] Inherits -> <<1, Committed.height>>
      [] Refresh -> <<3, c.final.height>>
      [] OTHER -> <<2, 0>>
\* A peer may offer the included cut as soon as it lands. These blocks
\* always fit the new limit. Only a finalized landing can serve as witness.
Peer(step) ==
    IF step \notin {12, 13} THEN 0
    ELSE IF c.final = c.included /\ Within(Applied + 1, c.included) THEN 1 ELSE 2
Observation(step) ==
    <<Mode, step, Probe[1], Applied, AnchorNumber, Committed.height,
      Frontier, c.final.height, Probe[2], Peer(step)>>

\* Step 11 includes application if X succeeds. Each subsequent application
\* consumes a locally prepared block. L1 inclusion and finality stay separate.
Rows ==
    CASE p.stage = "checking" /\ p'.first.value = "nil" -> Append(history, Observation(11)')
      [] Applied' > Applied ->
           Append(history, IF Applied = 41 /\ Decision = "X" THEN Observation(11)'
                           ELSE Observation(14)')
      [] Frontier' > Frontier -> Append(history, Observation(12)')
      [] c'.final # c.final -> Append(history, Observation(13)')
      [] OTHER -> history

\* Start at a real generation boundary. There is no Comet block at
\* relative height zero. Packet must independently agree with storage.
ProofWindow == [Solo EXCEPT !.limit = 2, !.landTo = 44, !.exercise = "fromSwitch"]
WindowInit(input) ==
    /\ cfg = input
    /\ view = InitialView /\ boot = NewBoot /\ w = NewWal
    /\ s = NewSigner /\ p = NewProposal /\ chain = <<>>
    /\ f = NewFinalization /\ c = NewCheckpoint
    /\ inbox = InitialInbox /\ jobs = InitialJobs /\ history = <<>>
SwitchOrigin ==
    /\ InitialStart = 40 /\ inbox.start = 40
    /\ SwitchStart(Slot257(ParentCut))
    /\ Packet(40,41).parent = inbox.records[40].leaf

TraceInit ==
    /\ Init /\ cfg.elReady /\ cfg.base = 40
    /\ history = <<>>
PressureStep ==
    /\ Applied < 44 /\ Next
    \* No trust polls or pipelined decisions. Sample L1 only between
    \* applications, before selecting a new anchor for the next block.
    /\ UNCHANGED <<c.matched, c.waitedForRecord>>
    /\ Decided > Applied => UNCHANGED <<chain, f.votes, c.candidate>>
    /\ (Frontier' # Frontier \/ c'.final # c.final) =>
          Decided = Applied /\ c.candidate = Committed
    /\ history' = Rows
========================================================================
