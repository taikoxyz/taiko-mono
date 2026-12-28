------------------------- MODULE UpgradeSchedule -------------------------
EXTENDS Naturals

\* START-10.1-3e..5c. Write times are relative to the fixture's origin.
\* The Inbox stores the next ruleset and its time even on cancellation.
Age == 7200
Empty == [active |-> 0, following |-> 0, at |-> 0, stop |-> 0]
Rules(now,number,time) == [now |-> now, kind |-> 1, rule |-> number, time |-> time]
Stop(now,time) == [now |-> now, kind |-> 2, rule |-> 0, time |-> time]

\* Kind 3 supplies the wrong generation. The rules calls in this fixture
\* use either the existing number or its successor.
Status(s,c) ==
    LET earliest == c.now + Age
    IN CASE c.kind = 3 -> 5
         [] c.kind = 1 ->
               IF c.now < s.at /\ earliest >= s.at THEN 2
               ELSE IF c.time < earliest THEN 4 ELSE 1
         [] OTHER ->
               IF s.stop # 0 /\ earliest >= s.stop THEN 3
               ELSE IF c.time # 0 /\ c.time < earliest THEN 4 ELSE 1
Write(s,c) ==
    IF Status(s,c) # 1 THEN s
    ELSE IF c.kind = 1
    THEN [s EXCEPT !.active = IF c.now >= s.at THEN s.following ELSE @,
                   !.following = c.rule, !.at = c.time]
    ELSE [s EXCEPT !.stop = c.time]

\* START-10.1-14a..14d. The client implements ruleset 0. Compare a
\* candidate's own time with rulesTime and its parent's time with stopTime.
\* Decision codes mean proceed (1), unsupported ruleset (2) or planned stop (3).
Selected(s,origin,t) == IF t >= origin + s.at THEN s.following ELSE s.active
Decision(s,origin,p,t) ==
    IF s.stop # 0 /\ p >= origin + s.stop THEN 3
    ELSE IF Selected(s,origin,t) # 0 THEN 2 ELSE 1
===========================================================================
