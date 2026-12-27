------------------------------ MODULE Recovery ------------------------------
EXTENDS Finalization

\* recover has finalized at R without moving the checkpoint. The event is
\* the first local evidence. An invalid decided anchor is a fault input.
Discover ==
    /\ inbox.generation > s.domain /\ s.source = "none"
    /\ (Applied = 43 /\ Saved < 2) \/ Applied >= 44
    /\ \E via \in {"poll","proposal","session","decided"} :
         /\ IF Reopened THEN via = "poll" /\ s.phase = "checking"
            ELSE s.phase = IF via = "session" THEN "checking" ELSE "live"
         /\ via \in {"proposal","decided"} => Applied = 43 /\ Saved = 0
         /\ s' = [s EXCEPT !.source = via,
                   !.phase = IF via = "proposal" THEN "retired" ELSE "halted"]

\* The fixed record binds A at R. The current fallback list may already
\* be B. Genesis validation includes the full chain ID and EL state root.
Record == [start |-> 41, keys |-> "A", block |-> RecoveryBlock, valid |-> TRUE]
Offers == {Record, [Record EXCEPT !.keys = "B"], [Record EXCEPT !.start = 42],
           [Record EXCEPT !.block = 101], [Record EXCEPT !.valid = FALSE]}
\* Operator action after detecting supersession. Preserve both signing
\* files. A new app must match the recovery start before getting a key.
Install ==
    /\ s.phase \in {"halted","retired"} /\ s.source \in {"poll","proposal"}
    /\ \E offer \in Offers :
         IF offer = Record
         THEN /\ s' = [NewSigner EXCEPT !.domain = 1, !.source = s.source,
                        !.phase = "checking", !.step = s.step, !.offer = <<offer>>]
              /\ chain' = <<>> /\ f' = NewFinalization /\ p' = NewProposal
              /\ view' = [OwnL1(offer.block, "h101") EXCEPT !.atR = "recovery"]
              /\ c' = [NewCheckpoint EXCEPT !.final = Origin, !.matched = Unmatched,
                         !.included = Origin, !.candidate = Origin]
         ELSE /\ s' = [s EXCEPT !.phase = "invalid", !.offer = <<offer>>]
              /\ UNCHANGED <<p, chain, f, view, c>>

RecoverySafety ==
    /\ s.source # "none" =>
         inbox.generation = 1 /\ inbox.start = (IF Admission THEN AdmissionStart ELSE IF Joining THEN 42 ELSE 41)
    /\ s.phase \in {"halted","retired","invalid"} => ~Trusted
    /\ s.source \in {"session","decided"} => s.phase = "halted"
    /\ s.source = "poll" /\ ~Recovered => s.phase \in {"halted","invalid"}
    /\ s.source = "proposal" /\ ~Recovered => s.phase \in {"retired","invalid"}
    /\ s.phase = "invalid" => ~Recovered /\ s.offer # <<Record>>
    /\ Recovered =>
         /\ s.offer = <<Record>> /\ ~Admit(0, Applied + 1)
         /\ s.phase = "live" => c.matched.height >= 41 /\ cfg.fault = "none"
         /\ Power(42) = [A |-> 1, B |-> 0] /\ Power(43) = [A |-> 1, B |-> 0]
         /\ s.source \in {"poll","proposal"} /\ cfg.base = 41
         /\ c.final.height = 41 => c.final.el = "e41"
         /\ c.final.height > 41 => cfg.batch = "race" /\ c.final.height = 42
         /\ Decided >= 42 => c.cuts[1].pin >= 102 /\ Decision = "X"
         /\ Decided >= 43 => f.precommits[43] = {"A"}
RecoveryOrder ==
    /\ s'.source # s.source =>
         /\ s.source = "none" /\ ~Recovered /\ UNCHANGED <<c, chain, f, p, view>>
         /\ s'.phase = IF s'.source = "proposal" THEN "retired" ELSE "halted"
    \* A stopped node cannot freeze L1 or another lander's pending job.
    /\ s.phase \in {"halted","retired","invalid"} /\ ~Recovered' =>
         /\ UNCHANGED <<p,chain,f,view,s.step>>
         /\ c' = [c EXCEPT !.included = c'.included]
         /\ s' # s =>
              \/ s'.phase = "invalid"
              \/ ExitRun /\ s.launch \in {"installed","replaying"} /\ s'.launch = "exited"
              \/ LocalVoteWindow /\ (s'.vote45 # s.vote45 \/ s'.precommit45 # s.precommit45)
              \/ CheckpointExit /\ s.launch = "exited" /\ s' = [s EXCEPT !.evidence = "blocked"]
    /\ IF s'.domain = s.domain
       THEN FinalOrder /\ AnchorOrder /\ CheckpointOrder /\ [ProposalOrder]_p
       ELSE /\ ~Recovered /\ Recovered' /\ s.phase \in {"retired","halted"}
            /\ s'.phase = "checking" /\ c'.matched = Unmatched /\ UNCHANGED s.step
            /\ Applied' = 41 /\ Decided' = 41 /\ c'.final.el = c.final.el
            /\ c'.final.height = c.final.height /\ p'.stage = "checking"
            /\ f'.votes[43] = {} /\ f'.precommits[43] = {} /\ c'.cuts = <<>>
=============================================================================
