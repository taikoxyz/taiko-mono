-------------------------- MODULE AnchorClock ---------------------------
EXTENDS Naturals, Sequences

\* Milliseconds spent waiting between samples. Response time is outside
\* the model. A pending sample starts a fresh observation window.
RetryStart == 100
NextPause(t) == IF t < 2500 THEN 2 * t ELSE 5000
Conflicts(previous, at, conflict) ==
    IF ~conflict THEN <<>> ELSE IF previous = <<>> THEN <<at>> ELSE previous
Persistent(since, at) ==
    since # <<>> /\ at >= Head(since) + 5000
ImpossibleTimestamp(ownTime, ownHeight, targetTime, targetHeight) ==
    targetTime < ownTime + (targetHeight - ownHeight)
=========================================================================
