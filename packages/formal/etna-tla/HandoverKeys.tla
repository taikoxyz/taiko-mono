--------------------------- MODULE HandoverKeys ---------------------------
EXTENDS Snapshot

\* COMM-4.3-8b. Candidate usability is a post-state input. Only a fallback
\* decision depends on list availability after the EL update.
ChooseSet(usable, held) ==
    IF usable THEN "candidate" ELSE IF held THEN "fallback" ELSE "waiting"

\* FallbackHandover reaches the limit at 45. The longer rotation runs
\* have room to continue. In the second window the empty seat may
\* still leave the stored stake below the anchored minimum at 45.
ListHeld == f.build44 = "stored" \/ cfg.handover = "ready"
Expected47 ==
    IF SixNodes /\ ~(SeatRefresh /\ ExitAt = 254) /\ cfg.rotation # 37
    THEN "candidate" ELSE "fallback"
Resumed44 ==
    /\ Handover /\ Applied = 44 /\ s.stores = "same" /\ s.phase = "live" /\ Trusted
    /\ Within(45, c.candidate)
Request45 ==
    /\ Resumed44 /\ Decided = 44 /\ f.keys45 = "idle"
    /\ cfg.handover \in {"local","peer"} /\ f.build44 = "lost"
    /\ f' = [f EXCEPT !.keys45 = IF cfg.handover = "local" THEN "empty" ELSE "judging"]

\* After a placeholder the proposer tries again, whereas the peer call
\* stays open. Both return with an accepted envelope and a cached list.
\* A cold decision can instead need the list inside FinalizeBlock.
Supply45 ==
    /\ Resumed44 /\ f.keys45 \in {"empty","judging","waiting"}
    /\ f' = [f EXCEPT !.keys45 = IF @ = "waiting" THEN "available" ELSE "cached"]

\* Comet delivers a valid decision as an external input. No local vote
\* or proposal callback is implied by delivery on the two cold paths.
HandoverDecision ==
    /\ Resumed44 /\ Decided = 44
    /\ f.keys45 = "cached" \/ cfg.handover \in {"cold","stored","ready"}
    /\ chain' = Append(chain, 45)

Select47 ==
    /\ f.keys45 # "waiting"
    /\ LET held == ListHeld \/ f.keys45 \in {"cached","available"}
           usable == IF Boundary THEN BoundaryCandidate(PostState(Absolute(45),FALSE),Absolute(45)) # 0
                     ELSE FALSE
           choice == ChooseSet(usable, held)
       IN f' = [f EXCEPT !.keys45 = choice, !.finalized45 = (choice # "waiting")]

HandoverSafety ==
    /\ f.keys45 # "idle" => Handover
    /\ Handover /\ (f.keys45 # "idle" \/ Decided = 45) =>
         /\ Applied >= 44 /\ s.stores = "same" /\ s.phase = "live"
         /\ Trusted \/ ((AtSnapshotLimit \/ PendingStakeSwitch)
                         /\ c.final.height = c.matched.height + 1
                         /\ c.matched.height = Decided - cfg.limit)
         /\ c.cuts[3] = XCut
         /\ (cfg.handover = "ready") <=> SixNodes
         /\ f.selection = IF SixNodes THEN "idle" ELSE "candidate"
         /\ (f.build44 = "stored") <=> (cfg.handover = "stored")
         /\ f.keys45 = "empty" => cfg.handover = "local" /\ Decided = 44
         /\ f.keys45 = "judging" => cfg.handover = "peer" /\ Decided = 44
         /\ f.keys45 = "cached" => cfg.handover \in {"local","peer"}
         /\ f.keys45 \in {"waiting","available"} =>
              cfg.handover = "cold" /\ Decided = 45 /\ Applied = 44
         /\ f.finalized45 <=> (f.keys45 = Expected47)

HandoverOrder ==
    /\ f.keys45 # f'.keys45 =>
         /\ Applied = 44 /\ Applied' = 44 /\ UNCHANGED <<chain, s, c>>
         /\ CASE f'.keys45 \in {"empty","judging","waiting"} -> f.keys45 = "idle"
              [] f'.keys45 = "cached" -> f.keys45 \in {"empty","judging"}
              [] f'.keys45 = "available" -> f.keys45 = "waiting"
              [] OTHER -> f'.keys45 = Expected47 /\
                   CASE cfg.handover \in {"stored","ready"} -> ListHeld /\ f.keys45 = "idle"
                     [] cfg.handover = "cold" -> f.keys45 = "available"
                     [] OTHER -> f.keys45 = "cached"
    /\ Handover /\ Decided = 44 /\ Decided' = 45 =>
         IF cfg.handover \in {"local","peer"} THEN f.keys45 = "cached" ELSE f.keys45 = "idle"

\* Neither delivery nor the missing L1 answer is fair. Once delivered,
\* a decision must reach the wait or Commit, and a reply unblocks it.
HandoverProgress ==
    /\ (Resumed44 /\ cfg.handover \in {"local","peer"}) ~> (f.keys45 # "idle")
    /\ (Handover /\ Decided = 45) ~> (f.keys45 = "waiting" \/ Applied = 45)
    /\ (Handover /\ Decided = 45 /\ (f.keys45 \in {"available","cached","fallback"}
                                       \/ ListHeld)) ~> (Applied = 45)

NoLocalPlaceholder == ~(f.keys45 = "empty")
NoPeerListWait == ~(f.keys45 = "judging")
NoDecidedListWait == ~(f.keys45 = "waiting" /\ ~f.finalized45)
NoListAfterExecution == ~(f.keys45 = "available" /\ Applied = 44)
NoPendingFallback == ~(Handover /\ f.finalized45 /\ Applied = 44)
NoLocalHandover == ~(cfg.handover = "local" /\ Applied = 45)
NoPeerHandover == ~(cfg.handover = "peer" /\ Applied = 45)
NoColdHandover == ~(cfg.handover = "cold" /\ Applied = 45)
NoStoredHandover == ~(cfg.handover = "stored" /\ Applied = 45)
============================================================================
