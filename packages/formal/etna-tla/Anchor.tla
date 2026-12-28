----------------------------- MODULE Anchor -----------------------------
EXTENDS Committee, Signer

\* The parent has a trusted anchor at 100. X witnesses 101 or recovery block R.
\* Y can carry the same witness or inherit the parent's trusted anchor.
Target == IF Recovered THEN [number |-> RecoveryBlock, hash |-> "recovery"]
          ELSE [number |-> 101, hash |-> "h101"]
OwnL1(head, hash) == [reply |-> "ok", finalized |-> head, at101 |-> hash, atR |-> "unknown"]
InitialView ==
    CASE cfg.l1 = "confirmed" -> OwnL1(101, "h101")
      \* A visible matching header alone is insufficient.
      [] cfg.l1 = "lag" -> OwnL1(100, "h101")
      [] OTHER -> [reply |-> cfg.l1, finalized |-> 0, at101 |-> "unknown", atR |-> "unknown"]

\* Each answer is for the requested number, even when the head is newer.
Final == view.reply = "ok" /\ view.finalized >= Target.number
Confirmed == Final /\ IF Recovered THEN view.atR = Target.hash ELSE view.at101 = Target.hash
NeedsWitness(block) == block = "X" \/ (block = "Y" /\ cfg.sameAnchor)
CanAccept(block) == ~NeedsWitness(block) \/ Confirmed

\* No fairness on the local L1. Repeated inconclusive reads stutter.
\* A conflict is established finality evidence, not a single RPC failure.
Observe ==
    /\ ~Final
    /\ LET tip == IF KeyRestart THEN 101 ELSE 102
       IN view' \in {OwnL1(tip, "h101"), OwnL1(tip, "other")}

Verdict(block) ==
    IF CanAccept(block) THEN "confirmed"
    ELSE IF Final THEN "halted" ELSE "waiting"
==========================================================================
