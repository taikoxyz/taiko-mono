--------------------------- MODULE SignHistory ---------------------------
EXTENDS Naturals

\* RECOV-8.2-2. The last signature belongs to the selected chain ID.
\* At the height below it only the original stores may resume.
CanResumeAt(head, last, owns) ==
    head >= last \/ (last = head + 1 /\ owns)
=========================================================================
