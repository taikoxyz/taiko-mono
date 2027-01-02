--------------------------- MODULE ShutdownSample ---------------------------
EXTENDS Naturals, Sequences

\* Each pair reports the observed ABCI exit and a classified launcher stop.
\* 1 = Etna's disconnect observer exited 1. 2 = the Comet proxy trapped
\* its own SIGTERM and exited 0. Only the process fixture checks the logs.
DisconnectResults(stopped) ==
    IF stopped THEN {<<2,1>>, <<2,2>>} ELSE {<<0,0>>}

ShutdownOrder(log, eventColumn, closed, appColumn) ==
    \A i \in DOMAIN log :
         LET row == log[i]
             app == row[appColumn]
             launcher == row[appColumn+1]
         IN IF row[eventColumn] = closed
            THEN app = 2 /\ launcher \in 1..2
            ELSE app = 0 /\ launcher = 0
===========================================================================
