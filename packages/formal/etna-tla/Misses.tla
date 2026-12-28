------------------------------ MODULE Misses ------------------------------
EXTENDS Parent, Bond

\* The devnet deployment uses 10/30. Express stake in thousandths of
\* minStake. All three deductions are exact in this unit.
DevnetRule == [every |-> 10, release |-> 30, bps |-> 1000, minimum |-> 1000]
MissKey == IF cfg.rotation = 39 THEN 4 ELSE 6
StopAt == IF MissEligibility THEN 117 ELSE IF MissRetry \/ cfg.rotation \in {35,37} THEN 225 ELSE 226
RetryStore == IF cfg.rotation \in {41,42} THEN 257 ELSE 258
RetryWithVote == cfg.rotation \in {42,44}
PayoutFails(h) == MissRetry /\ h \in 256..(RetryStore-1)
Offline(h) == h \in (StopAt+1)..(CASE MissEligibility -> 132
                                    [] RetryWithVote -> RetryStore-2 [] OTHER -> 260)
\* Node readiness does not determine the parent vote carried by the
\* successor. A nil vote and an absent vote have the same effect here.
ReturnVote(h) == MissEligibility /\ h \in 133..139
LiveCandidate(bond) ==
    LET tag == IF MissKey = 4 /\ bond.eff = 1800 THEN SharedReduced ELSE bond.eff
    IN IF bond.held THEN [members |-> tag, stake |-> 6000 + bond.eff]
       ELSE [members |-> 10, stake |-> 6000]
BeforeMiss ==
    [height |-> IF MissEligibility THEN 116 ELSE 224,
     full |-> IF MissEligibility THEN 1 ELSE 128,
     seats |-> IF MissEligibility THEN [members |-> 0, stake |-> 0]
               ELSE LiveCandidate(Seated(2000)),
     bond |-> Seated(2000), missed |-> FALSE, bit |-> FALSE]

\* CONS-3.4-7a. The vote in H belongs to H-1. Fallback includes key 4
\* and excludes key 6. Read the live seat as the parent left it.
MissPost(old, h, parentSet, late) ==
    LET missed == MissKey \in Keys(Roster(parentSet)) /\ (Offline(h-1) \/ late)
        bit == missed /\ old.bond.held
        deposit == IF h = 270 THEN 42 ELSE 0
        \* CONS-3.2-13. A failed payout rolls back every storage write.
        \* The vote and bitmap remain observations of this block.
        post == IF PayoutFails(h) THEN old
                ELSE ApplyBond(old,h,bit,deposit,DevnetRule,LiveCandidate,FALSE)
    IN [post EXCEPT !.missed = missed, !.bit = bit]

\* Derive the expected history from the stop height, independently of
\* the running counter, mapped seat, fee calculation and stored roster.
ReleaseSafety(post,h) ==
    LET n == IF h <= StopAt+1 THEN 0 ELSE h - (StopAt+1)
        last == IF StopAt = 225 THEN 258 ELSE 261
        eff == CASE n < 10 -> 2000 [] n \in 10..19 -> 1800 [] n \in 20..29 -> 1620
                 [] OTHER -> IF h < 270 THEN 1458 ELSE 1500
        full == CASE h < 256 -> <<2000,8000>> [] h >= 384 -> <<1500,7500>>
                  [] OTHER -> IF StopAt = 225 THEN <<10,6000>> ELSE <<1620,7620>>
    IN /\ post.height = h /\ post.full = (h \div 128) * 128
       /\ post.missed = (n > 0 /\ h <= last) /\ post.bit = (n \in 1..30)
       /\ post.bond.count = IF n < 30 THEN n ELSE 0
       /\ post.bond.held = (n < 30 \/ h >= 270)
       /\ post.bond.eff = eff
       /\ post.bond.paid + eff = IF h < 270 THEN 2000 ELSE 2042
       /\ <<post.seats.members, post.seats.stake>> = full

\* In both schedules the bond is live before the first candidate
\* store. Only the shared key owes votes before 130.
EligibilitySafety(post,h) ==
    LET first == IF cfg.rotation = 39 THEN 119 ELSE 131
        savedFee == IF cfg.rotation = 39 /\ h >= 128 THEN 200 ELSE 0
        nextFee == IF cfg.rotation = 39 THEN 138 ELSE 140
        later == IF cfg.rotation = 39 THEN 380 ELSE 200
    IN /\ post.height = h /\ post.full = IF h < 128 THEN 1 ELSE 128
       /\ post.bond.held /\ post.bit = post.missed
       /\ post.missed = (post.bond.count > 0)
       /\ IF h <= 133 THEN post.bond.count = IF h < first THEN 0 ELSE h-first+1
          ELSE post.bond.count \in (0..(h-134)) \cup {h-first+1}
       /\ post.bond.paid + post.bond.eff = 2000
       /\ IF h < nextFee THEN post.bond.paid = savedFee
          ELSE IF post.bond.count = h-first+1 THEN post.bond.paid = later
          ELSE post.bond.paid \in {savedFee,later}
       /\ post.seats.stake = IF h < 128 THEN 0 ELSE 8000 - savedFee
       /\ post.seats.members = IF h < 128 THEN 0 ELSE IF savedFee = 0 THEN 2000 ELSE SharedReduced
\* Independent of the rounding and fee operators. Even a late reset
\* must preserve any prior charge and the candidate stored at 128.
EligibilityStep(old,post) ==
    /\ post.bond.count = IF post.missed THEN old.bond.count + 1 ELSE 0
    /\ post.bond.eff = CASE post.bond.count = 10 -> 1800
                         [] post.bond.count = 20 -> 1620
                         [] OTHER -> old.bond.eff
\* No state survives a failed call, including the count increment. A
\* retry reads the new parent vote, which may interrupt the streak.
RetrySafety(post,h) ==
    LET pending == h < RetryStore
        released == ~pending /\ ~RetryWithVote
    IN /\ post.height = IF pending THEN 255 ELSE h
       /\ post.full = IF pending THEN 128 ELSE RetryStore
       /\ post.missed = IF RetryWithVote THEN pending ELSE h <= 258
       /\ post.bit = IF RetryWithVote THEN pending ELSE h <= RetryStore
       /\ post.bond.count = IF pending THEN 29 ELSE 0
       /\ post.bond.held = ~released
       /\ post.bond.eff = IF released THEN 1458 ELSE 1620
       /\ post.bond.paid + post.bond.eff = 2000
       /\ <<post.seats.members,post.seats.stake>> =
            CASE pending -> <<2000,8000>> [] released -> <<10,6000>> [] OTHER -> <<1620,7620>>
MissSafety(post,h) ==
    CASE MissEligibility -> EligibilitySafety(post,h)
      [] MissRetry /\ h >= 256 -> RetrySafety(post,h)
      [] OTHER -> ReleaseSafety(post,h)
============================================================================
