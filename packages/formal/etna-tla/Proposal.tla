---------------------------- MODULE Proposal ----------------------------
EXTENDS Anchor

\* A is unlocked at 42/0. The committed prefix through 41 is implicit.
Transient == {"timeout", "disconnect", "syncing"}
\* X proves a new key hash. In both fixtures the list starts unavailable,
\* independently of whether the post-state will supply a usable committee.
WaitForProposal == cfg.l1 = "confirmed" /\ (KeyScenario \/ cfg.outcome \in Transient)
NewProposal ==
    [stage |-> "checking", first |-> [height |-> 42, round |-> 0, value |-> "none"],
     peer |-> "none", mail |-> "empty", late |-> FALSE, alert |-> FALSE,
     precommit |-> "none", locked |-> FALSE,
     round |-> 0, local |-> 0, retry |-> "none", second |-> {}, prefetched |-> FALSE]

Emit(value) ==
    /\ CanSign(42)
    /\ p' = [p EXCEPT !.stage = "voted", !.alert = BadX,
           !.first = [height |-> 42, round |-> p.local, value |-> value]]
Inspect ==
    /\ p.stage = "checking"
    /\ IF BadX \/ ~CanAccept("X") \/ ~Within(42, XCut) \/ cfg.outcome = "invalid" THEN Emit("nil")
       ELSE IF WaitForProposal THEN p' = [p EXCEPT !.stage = "waiting"]
       ELSE Emit("X")
Restore ==
    /\ p.stage = "waiting"
    /\ p' = [p EXCEPT !.stage = "ready", !.late = (Decision # "none"),
                      !.prefetched = KeyScenario]
Return == p.stage = "ready" /\ Emit("X")

PeerVote ==
    /\ p.stage # "checking" /\ cfg.b42 > 0 /\ p.peer = "none"
    /\ p' = [p EXCEPT !.peer = IF cfg.peerX THEN "X" ELSE "nil"]
\* A queued vote and timeout are processed together after the call returns.
Queue ==
    /\ p.stage \in {"waiting","ready"} /\ p.peer # "none" /\ p.mail = "empty"
    /\ p' = [p EXCEPT !.mail = "queued"]
Drain ==
    /\ p.stage = "voted" /\ p.mail = "queued"
    /\ p' = [p EXCEPT !.mail = "drained"]

\* Count the round-0 participants and the subset that prevoted X separately.
VotesZero ==
    (IF p.stage = "voted" /\ p.mail # "queued" THEN {"A"} ELSE {})
    \cup (IF p.peer # "none" THEN {"B"} ELSE {})
ForX == {v \in VotesZero : (IF v = "A" THEN p.first.value ELSE p.peer) = "X"}

\* One installed voter, one delivered proposal and one successful read
\* of the pinned L1 data. The worker can run before either signature or
\* after both. No vote is scheduled inside an unfinished refresh.
Polled42 ==
    c.final = c.included /\ (Applied < c.final.height \/ Matched \/ c.revoked)
Poll42 ==
    /\ CheckpointVote /\ ~Polled42
    /\ FinalizeLanding \/ (ReadRecord /\ ~c'.waitedForRecord)
Precommit42 ==
    /\ p.stage = "voted" /\ p.precommit = "none" /\ CanSign(42)
    /\ Quorum(42, VotesZero)
    /\ LET lock == Quorum(42, ForX)
       IN p' = [p EXCEPT !.precommit = IF lock THEN "X" ELSE "nil", !.locked = lock]
BallotDone == Polled42 /\ (c.revoked \/ p.precommit # "none")

\* A quorum for anything but no block quorum allows nil precommits and
\* a round change. A catches up separately if B advanced on its own.
FinishZero ==
    /\ p.round = 0 /\ Decision = "none"
    /\ Quorum(42, VotesZero) /\ ~Quorum(42, ForX)
    /\ p' = [p EXCEPT !.round = 1]
\* B can have decided Y without A receiving the commit. A can still
\* time out into round 1 and inspect Y until Learn changes its stage.
Join ==
    /\ p.stage = "voted" /\ p.mail # "queued"
    /\ p.local = 0 /\ p.round = 1
    /\ p' = [p EXCEPT !.local = 1]
VoteY ==
    /\ p.round = 1
    \* Empty rounds while the proposer has no usable anchor stutter.
    /\ Within(42, Cut42("Y"))
    /\ \/ /\ Decision = "none" /\ cfg.b42 > 0 /\ "B" \notin p.second
          /\ p' = [p EXCEPT !.second = @ \cup {"B"}]
       \/ /\ p.stage = "voted" /\ p.local = 1 /\ p.retry = "none" /\ CanSign(42)
          /\ IF CanAccept("Y")
                THEN p' = [p EXCEPT !.retry = "Y", !.second = @ \cup {"A"}]
                ELSE p' = [p EXCEPT !.retry = "nil"]

\* With timely delivery, a strict block quorum yields matching precommits.
Decide42 ==
    /\ Decision = "none"
    /\ Within(42, IF p.round = 0 THEN XCut ELSE Cut42("Y"))
    /\ IF p.round = 0 THEN Quorum(42, ForX) ELSE Quorum(42, p.second)
    /\ chain' = Append(chain, IF p.round = 0 THEN "X" ELSE "Y")
    /\ UNCHANGED p
Learn ==
    /\ p.stage = "voted" /\ p.mail # "queued" /\ Decision # "none"
    /\ p' = [p EXCEPT !.stage = "learned", !.local = p.round]
Learned == p.stage = "learned" \/ (p.stage = "sync" /\ Decision # "none" /\ Applied >= 41)
ProposalWork ==
    IF CheckpointVote
    THEN /\ c.final = ParentCut \/ Polled42
         /\ Inspect \/ Precommit42
         /\ UNCHANGED chain
    ELSE \/ Decide42
         \/ /\ Inspect \/ Return \/ PeerVote \/ Drain \/ FinishZero \/ Join \/ VoteY \/ Learn
            /\ UNCHANGED chain

Pending == p.stage \in {"checking","waiting","ready","sync"}
ProposalSafety ==
    /\ Pending <=> p.first.value = "none"
    /\ Pending => p.local = 0 /\ p.mail # "drained" /\ "A" \notin p.second
    /\ p.mail = "queued" => p.local = 0 /\ p.stage \in {"waiting","ready","voted"}
    /\ p.stage \in {"waiting","ready"} => WaitForProposal
    /\ p.prefetched <=> (KeyScenario /\ (p.stage = "ready" \/ p.first.value = "X"))
    /\ KeyScenario /\ cfg.b42 = 2 /\ Pending => Decided = 41
    /\ p.first.height = 42 /\ p.first.round = 0
    /\ ~Pending => p.first.value =
         IF cfg.l1 # "confirmed" \/ cfg.outcome = "invalid" \/ p.alert \/ 42 - cfg.xHeight > cfg.limit
         THEN "nil" ELSE "X"
    /\ p.precommit # "none" => CheckpointVote /\ p.precommit = p.first.value
    /\ p.locked <=> (p.precommit = "X")
    /\ CheckpointVote =>
         /\ Decided = 41 /\ Applied = 41 /\ p.round = 0
         /\ Polled42 => (c.revoked <=> cfg.fault = "anchorEL") /\ (Trusted <=> ~BadX)
         /\ c.final = ParentCut => Trusted
    /\ p.round = 1 /\ cfg.b42 # 3 => ~Pending /\ p.mail # "queued"
    /\ p.round = 1 /\ cfg.b42 = 0 => p.first.value = "nil"
    /\ p.round = 1 /\ cfg.b42 > 0 => p.peer # "none"
    /\ p.peer # "none" => p.peer = IF cfg.peerX THEN "X" ELSE "nil"
    /\ p.second # {} => p.round = 1
    /\ "A" \in p.second <=> p.retry = "Y"
    /\ p.retry # "none" => p.local = 1
    /\ Decision = "X" =>
        /\ p.round = 0
        /\ CASE cfg.b42 = 0 -> p.first.value = "X"
             [] cfg.b42 = 2 -> p.first.value = "X" /\ p.peer = "X"
             [] cfg.b42 = 3 -> p.peer = "X"
    /\ Decision = "Y" =>
        CASE cfg.b42 = 0 -> p.second = {"A"}
          [] cfg.b42 = 2 -> p.second = {"A","B"}
          [] cfg.b42 = 3 -> "B" \in p.second
    /\ Learned => Decision # "none" /\ p.local = p.round

ProposalOrder ==
    /\ ~Pending => UNCHANGED p.first
    /\ p.stage = "checking" =>
        p'.stage = IF WaitForProposal THEN "waiting" ELSE "voted"
    /\ p'.precommit # p.precommit =>
         /\ p.precommit = "none" /\ p.stage = "voted" /\ p.first.value = p'.precommit
    /\ CheckpointVote =>
         /\ ~c.revoked /\ (c.final = ParentCut \/ Polled42)
         /\ UNCHANGED c
    /\ p.retry # "none" => UNCHANGED p.retry
    /\ p'.retry # p.retry =>
        /\ ~Learned /\ p.local = 1 /\ p.mail # "queued"
        /\ p'.retry = IF cfg.sameAnchor /\ (view.finalized < 101 \/ view.at101 # "h101")
                      THEN "nil" ELSE "Y"
    /\ p'.late /\ ~p.late => p.stage = "waiting" /\ Decision = IF KeyScenario THEN "X" ELSE "Y"
    /\ p'.prefetched # p.prefetched => p.stage = "waiting" /\ p'.stage = "ready"
    /\ p.stage = "waiting" => p'.stage \in {"waiting","ready"}
    /\ p.mail # "empty" => p'.mail # "empty"
    /\ p'.mail = "drained" => ~Pending
    /\ p'.local > p.local => ~Pending
    /\ Learned' => p.stage = "voted" /\ Decision # "none"
    /\ p'.stage = "voted" /\ Pending => p.stage \in {"checking","ready"}
==========================================================================
