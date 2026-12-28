---------------------------- MODULE WalReplay ----------------------------
EXTENDS Finalization

\* Non-initial height 44. f retains the block votes at 44/0. C prevotes
\* nil. Only A observes the X quorum before the precommit timeout.
\* w separates the volatile lock from the votes signed at 44/1.
NewWal == [lock |-> "none", proposal |-> "none", vote |-> "none",
           pol |-> "none", precommit |-> "none", peers |-> "none"]
Peers == {"B","C"}

\* Stock enterPrecommit locks before sending the block vote. In this
\* fixture those two operations form one step. Restart loses memory,
\* preserving the owner's stores, signing file and already sent votes.
TrackLock ==
    IF WalMode /\ "A" \in (f'.precommits[44] \ f.precommits[44])
    THEN w' = [w EXCEPT !.lock = "X"]
    ELSE UNCHANGED w
ForgetLock ==
    IF WalMode THEN w' = [w EXCEPT !.lock = "pending"] ELSE UNCHANGED w

\* Recheck the target and admit the key through the shared launcher.
\* A retained marker includes a complete, replayable suffix in this bound.
ReplayWal ==
    /\ w.lock = "pending" /\ CanSign(44)
    /\ w' = [w EXCEPT !.lock = IF cfg.wal = "retained" THEN "X" ELSE "none"]

\* Round 0 ends with A's block precommit and nil from the peers. The
\* network can redeliver these votes even if local WAL replay was skipped.
\* A complete, valid proposal arrives before any round-1 polka at A.
EnterOne ==
    /\ w.proposal = "none" /\ w.lock # "pending" /\ CanSign(44)
    /\ f.precommits[44] = {"A"}
    /\ Quorum(44, f.precommits[44] \cup Peers)
    /\ ~Quorum(44, f.precommits[44])
    /\ \E block \in {"X","Y"} : w' = [w EXCEPT !.proposal = block]
VoteOne ==
    /\ w.proposal # "none" /\ w.vote = "none" /\ CanSign(44)
    /\ w' = [w EXCEPT !.vote = IF w.lock = "none" THEN w.proposal ELSE w.lock]

\* Both peer groups prevote the proposal. A newer block quorum can
\* release the old lock even if A just prevoted the locked block.
Support(value) ==
    (IF w.vote = value THEN {"A"} ELSE {})
    \cup (IF w.proposal = value THEN Peers ELSE {})
ObserveOne ==
    /\ w.vote # "none" /\ w.pol = "none"
    /\ LET value == IF Quorum(44, Support(w.proposal)) THEN w.proposal ELSE "split"
       IN w' = [w EXCEPT !.pol = value,
                !.lock = IF value = "split" \/ value = @ THEN @ ELSE "none"]
PrecommitOne ==
    /\ w.pol # "none" /\ w.precommit = "none" /\ CanSign(44)
    /\ IF w.pol = "split"
       THEN w' = [w EXCEPT !.precommit = "nil"]
       ELSE w' = [w EXCEPT !.lock = w.pol, !.precommit = w.pol]
\* Deliver peer precommits after A's local step. A split stops at the
\* round boundary. There is no model of round 2 or its decision.
DeliverOne ==
    /\ w.precommit # "none" /\ w.peers = "none"
    /\ w' = [w EXCEPT !.peers = IF w.pol = "split" THEN "nil" ELSE w.pol]
WalWork ==
    /\ WalMode
    /\ ReplayWal \/ EnterOne \/ VoteOne \/ ObserveOne \/ PrecommitOne \/ DeliverOne
DecideOne ==
    /\ WalMode /\ Decided = 43 /\ w.peers # "none"
    /\ Within(44, c.candidate)
    /\ \E block \in {"X","Y"} :
         /\ Quorum(44, (IF w.precommit = block THEN {"A"} ELSE {})
                       \cup (IF w.peers = block THEN Peers ELSE {}))
         /\ chain' = Append(chain, IF block = "X" THEN "X44" ELSE "Y44")

\* LIMIT-12-37. Only A can lose a lock here. Charge a departure on
\* prevote, never a later precommit justified by fresh evidence.
Departed == w.vote = "Y"
BelowThird ==
    LET pwr == Power(44)
    IN 3 * (IF Departed THEN pwr.A ELSE 0) < pwr.A + pwr.B + pwr.C

\* Check outcomes with explicit fixture weights, independent of Quorum.
Lost == s.stores = "same" /\ cfg.wal = "missing"
Split == w.vote = "X" /\ w.proposal = "Y" /\ cfg.b44 = 2
WalSafety ==
    IF ~WalMode THEN w = NewWal
    ELSE /\ Power(44) = IF cfg.b44 = 2 THEN [A |-> 2, B |-> 3, C |-> 1]
                        ELSE [A |-> 2, B |-> 5, C |-> 1]
         /\ f.precommits[44] \subseteq {"A"}
         /\ w # NewWal => Saved = 2 /\ f.precommits[44] = {"A"}
         /\ w.lock = "pending" => s.stores = "same" /\ w.proposal = "none"
         /\ w.proposal # "none" => s.phase = "live" /\ Trusted
         /\ w.proposal # "none" /\ w.pol = "none" =>
              w.lock = IF Lost THEN "none" ELSE "X"
         /\ w.vote # "none" =>
              /\ w.proposal \in {"X","Y"}
              /\ w.vote = IF Lost THEN w.proposal ELSE "X"
         /\ Departed <=> (Lost /\ w.proposal = "Y" /\ w.vote # "none")
         /\ BelowThird <=> ~(Departed /\ cfg.b44 = 2)
         /\ w.pol # "none" =>
              /\ w.vote # "none"
              /\ w.pol = IF Split THEN "split" ELSE w.proposal
              /\ w.precommit = "none" =>
                   w.lock = IF w.vote = "X" /\ w.pol # "Y" /\ ~Lost THEN "X" ELSE "none"
         /\ w.precommit # "none" =>
              /\ w.pol # "none"
              /\ w.precommit = IF Split THEN "nil" ELSE w.proposal
              /\ w.lock = IF Split THEN "X" ELSE w.proposal
         /\ w.peers # "none" => w.precommit = w.peers
         /\ WalShort => Decided = 43
         /\ Decided = 44 =>
              /\ w.peers = w.proposal /\ w.precommit = w.proposal
              /\ w.proposal \in {"X","Y"} /\ BlockAt(chain,42) # BlockAt(chain,44)
              /\ chain[3] = IF w.proposal = "Y" THEN "Y44" ELSE "X44"

WalOrder ==
    /\ w.lock # w'.lock =>
         \/ Saved = 1 /\ Saved' = 2 /\ w'.lock = "X"
         \/ s'.stores # s.stores /\ w'.lock = "pending"
         \/ w.lock = "pending" /\ CanSign(44)
            /\ w'.lock = IF cfg.wal = "missing" THEN "none" ELSE "X"
         \/ w.lock = "X" /\ w.pol = "none" /\ w'.pol = "Y" /\ w'.lock = "none"
         \/ w.pol \in {"X","Y"} /\ w.precommit = "none" /\ w'.precommit = w.pol
    /\ w.proposal # w'.proposal =>
         /\ w.proposal = "none" /\ w.lock # "pending" /\ f.precommits[44] = {"A"}
         /\ s.phase = "live" /\ w'.vote = "none"
    /\ w.vote # w'.vote =>
         /\ w.vote = "none" /\ w.pol = "none" /\ CanSign(44)
         /\ w.lock = "none" \/ w'.vote = w.lock
    /\ w.pol # w'.pol =>
         w.vote # "none" /\ w.pol = "none" /\ w'.precommit = "none"
    /\ w.precommit # w'.precommit =>
         w.precommit = "none" /\ w.pol # "none" /\ CanSign(44)
    /\ WalMode /\ Decided = 43 /\ Decided' = 44 => w.peers \in {"X","Y"}

WalProgress ==
    /\ (WalMode /\ Applied = 43 /\ s.phase = "live")
          ~> (s.phase = "checking" \/ Applied = 44 \/ (WalShort /\ w.peers = "nil"))

NoKeptLock == ~(s.stores = "same" /\ cfg.wal = "retained" /\ w.proposal = "Y"
                /\ w.vote = "X" /\ w.pol = "none")
NoMissingMarker == ~(Lost /\ w.lock = "none" /\ w.proposal = "Y"
                     /\ Saved = 2 /\ w.vote = "none")
NoSameBlock == ~(Lost /\ cfg.b44 = 2 /\ w.vote = "X" /\ Applied = 44 /\ BelowThird)
NoBelowThird == ~(Departed /\ BelowThird /\ Applied = 44)
NoAtThird == ~(Departed /\ ~BelowThird /\ Applied = 44)
NoUnlock == ~(s.stores = "same" /\ cfg.wal = "retained" /\ w.vote = "X"
              /\ w.pol = "Y" /\ w.lock = "none" /\ w.precommit = "none")
NoFreshPol == ~(s.stores = "same" /\ cfg.wal = "retained" /\ w.vote = "X"
                /\ w.precommit = "Y" /\ Applied = 44 /\ BelowThird)
NoSplitRound == ~(s.stores = "same" /\ w.peers = "nil" /\ WalShort /\ BelowThird)
NoContinuousLock == ~(s.stores = "running" /\ w.proposal = "Y" /\ w.vote = "X")
=============================================================================
