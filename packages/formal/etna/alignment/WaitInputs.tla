-------------------------- MODULE WaitInputs --------------------------
EXTENDS Etna

\* The same stimulus drives the app, stock consensus and socket tests.
\* Delivery choices and all observed outcomes stay in each projection.
Mode ==
    CASE Scenario = "FinalizeHandover" -> 6
      [] Scenario = "ConsensusLifecycle" -> 7
      [] Scenario \in {"ProposalWait", "RosterWait", "RosterLimit", "RosterProgress"} ->
          IF cfg.l1 = "lag" THEN 5
          ELSE CASE cfg.outcome = "invalid" -> 4
                 [] cfg.outcome = "syncing" -> 3
                 [] cfg.outcome = "disconnect" -> 2
                 [] cfg.outcome = "timeout" -> 1
=======================================================================
