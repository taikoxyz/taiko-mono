------------------------- MODULE OwnerTrace -------------------------
EXTENDS Etna, TLC, TraceData
VARIABLES history, mode

\* StoreRestore provides the durable vote at 44, application prefix
\* and restart gate. Only the launcher restarts after the first row.
Prefix == IF mode \in {121,131,141} THEN 43 ELSE 44
InitialOwner == CASE mode = 121 -> 1
                  [] mode \in {131,151} -> 0
                  [] mode \in {141,161} -> 2
                  [] mode = 171 -> 3
Seen(step) == \E i \in 1..Len(history) : history[i][2] = step
Last == history[Len(history)]
Owner == Last[7]
Event == Last[8]
Complete == history # <<>> /\
    (s.phase = "live" \/ (Event = 6 /\ Trusted /\ Seen(15)))

\* Events: 0 none, 1 waiting for trust, 2 ready to exec, 3 marker
\* written, 4 FilePV started, 5 write error, 6 waiting for commit.
\* Observer startup includes the first negative poll after handshake.
Sample(step, owner, event) ==
    LET query == CASE event \in {1,6} -> 3
                   [] step \in {9,12,18} -> 1
                   [] OTHER -> 0
        info == IF event \in {1,4,6} THEN 1 ELSE 0
    IN history' = Append(history,
        <<mode, step, Applied', IF Trusted' THEN 2 ELSE 0, c'.matched.height,
          Saved', owner, event, query, info>>)

\* A positive poll only requests exec. Each entry into newNode must
\* check eligibility again. Only a successful launch takes Activate.
Launch(step) ==
    /\ UNCHANGED vars
    /\ IF ENABLED Activate
       THEN IF Owner = 3 THEN Sample(step, Owner, 5) ELSE Sample(step, 1, 3)
       ELSE Sample(step, Owner, IF Trusted THEN 6 ELSE 1)

Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceInit ==
    /\ Init /\ s.cleanup = "none" /\ history = <<>>
    /\ mode \in IF s.stores = "same" THEN {121} ELSE {131,141,151,161,171}
    /\ Compatible
TraceNext ==
    /\ ~Complete /\ UNCHANGED mode
    /\ IF history = <<>>
       THEN \/ /\ Next /\ UNCHANGED <<s, c.matched, history>> /\ ~c'.waitedForRecord
               /\ Decided' <= Prefix
            \/ /\ Decided = Prefix /\ Applied = Prefix /\ UNCHANGED vars
               /\ Sample(1, InitialOwner, 0)
       ELSE \/ /\ ~Trusted /\ (Last[2] = 1 \/ Event = 1)
               /\ Next /\ ReadRecord /\ ~c'.waitedForRecord /\ Sample(3, Owner, 0)
            \/ /\ (Last[2] \in {15,17} \/ (Last[2] = 3 /\ ~Seen(9))
                   \/ (Last[2] = 1 /\ mode \notin {131,141}))
               /\ Launch(9)
            \/ /\ Last[2] = 3 /\ Seen(9) /\ ENABLED Activate
               /\ UNCHANGED vars /\ Sample(12, Owner, 2)
            \/ /\ Event = 2 /\ Launch(18)
            \/ /\ Event = 3 /\ Owner = 1 /\ Next /\ Activate /\ Sample(14, Owner, 4)
            \* One process kill preserves the marker. After a failed rename
            \* the test removes only the empty directory blocking the retry.
            \/ /\ ~Seen(15) /\ mode # 171
               /\ Event \in {2,3,6}
               /\ UNCHANGED vars /\ Sample(15, Owner, 0)
            \/ /\ Event = 5 /\ UNCHANGED vars /\ Sample(17, 0, 0)
    /\ Compatible'

Report ==
    IF Complete /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
========================================================================
