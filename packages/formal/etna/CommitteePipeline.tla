------------------------- MODULE CommitteePipeline -------------------------
EXTENDS Naturals, FiniteSets, Sequences
CONSTANT Fault
\* SPEC: CONS-3.2-13; STAKE-4.1-13b/14a/14c/16, STAKE-4.2-5/6/6a/7;
\* COMM-4.3-3/3a/8b/9/13/16; CONS-3.4-7a; STOR-B-21b.
\* Interface abstraction: authenticated prior signer/missing-key sets are inputs;
\* the omitted power must be strictly less than one third of the prior set.
\* No voting, quorum feasibility, crypto, malformed snapshot encoding or gas model.
\* Bounds: seven blocks, two seats, three keys, two successful lifecycle txs,
\* minStake=vpUnit=1, missLimit=2, releaseLimit=4, slash=ceil(stake/4).
\* Origin fallback overlaps bond A. 99 denotes the uint256 sentinel, not a stake.
Keys == {"A", "B", "C"}
Seats == 1..2
Empty == "none"
Power(t, b) == [k \in Keys |-> IF k \in {t[i] : i \in Seats} THEN b[k] ELSE 0]
Fallback == [k \in Keys |-> IF k \in {"A", "C"} THEN 1 ELSE 0]
Members(p) == {k \in Keys : p[k] > 0}
Total(p) == p["A"] + p["B"] + p["C"]
MissingPower(p, ks) == (IF "A" \in ks THEN p["A"] ELSE 0) +
  (IF "B" \in ks THEN p["B"] ELSE 0) + (IF "C" \in ks THEN p["C"] ELSE 0)
Snapshot(h, t, b) == [height |-> h, seats |-> t, power |-> Power(t, b)]
ChooseSet(snap, h, m) == IF snap.height = h /\ m # 99 /\
    Total(snap.power) >= m /\ Members(snap.power) # {} THEN snap.power ELSE Fallback
VARIABLE s
vars == <<s>>
Init == LET b == [k \in Keys |-> CASE k = "A" -> 12 [] k = "B" -> 4 [] OTHER -> 0]
            z == Snapshot(0, <<"A", "B">>, b)
        IN s = [h |-> 1, phase |-> "start", seats |-> <<"A", "B">>,
          stake |-> b, miss |-> <<0, 0>>, issued |-> {"A", "B"}, exited |-> {},
          snap |-> z, boundary |-> z, queue |-> <<Fallback, Fallback>>, reference |-> <<Fallback, Fallback>>,
          prev |-> [k \in Keys |-> 0],
          txLeft |-> 2, released |-> {}, reused |-> FALSE, failedFallback |-> FALSE,
          callFailed |-> FALSE, countAudit |-> [actual |-> <<0,0>>, expected |-> <<0,0>>],
          decisionAudit |-> [actual |-> Fallback, expected |-> Fallback],
          penaltyAudit |-> [before |-> b, after |-> b, seats |-> <<"A","B">>, counts |-> <<0,0>>]]

\* The bitmap source is the parent LIVE table, even if a tx changed it after
\* the parent's snapshot. Penalties run before release, then snapshot is stored.
Begin(ok, missing) ==
  /\ s.phase = "start" /\ s.h <= 7 /\ missing \subseteq Members(s.prev)
  /\ (Total(s.prev) = 0 \/ 3 * MissingPower(s.prev, missing) < Total(s.prev))
  /\ LET source == IF Fault = "snapshot-bitmap" THEN s.snap.seats ELSE s.seats
         counts == [i \in Seats |-> IF s.seats[i] = Empty THEN 0 ELSE
             IF source[i] \in missing THEN s.miss[i] + 1 ELSE 0]
         expected == [i \in Seats |-> IF s.seats[i] = Empty THEN 0 ELSE
             IF s.seats[i] \in missing THEN s.miss[i] + 1 ELSE 0]
         balances == [k \in Keys |-> IF k \in {s.seats[i] : i \in Seats} THEN
             LET i == CHOOSE j \in Seats : s.seats[j] = k IN
             s.stake[k] - (IF counts[i] > 0 /\ counts[i] % 2 = 0
                          THEN (s.stake[k] + 3) \div 4 ELSE 0) ELSE s.stake[k]]
         table == [i \in Seats |-> IF s.seats[i] # Empty /\
             (counts[i] >= 4 \/ balances[s.seats[i]] < 1) THEN Empty ELSE s.seats[i]]
         gone == {s.seats[i] : i \in {j \in Seats : s.seats[j] # Empty /\ table[j] = Empty}}
         snap == IF ok THEN Snapshot(s.h, table, balances) ELSE s.snap
         post == [s EXCEPT !.phase = "tx", !.callFailed = ~ok,
          !.seats = IF ok THEN table ELSE @, !.stake = IF ok THEN balances ELSE @,
          !.miss = IF ok THEN [i \in Seats |-> IF table[i] = Empty THEN 0 ELSE counts[i]] ELSE @,
          !.released = IF ok THEN @ \cup gone ELSE @,
          !.snap = snap, !.boundary = snap,
          !.countAudit = IF ok THEN [actual |-> counts, expected |-> expected] ELSE @]
     IN s' = [post EXCEPT !.penaltyAudit = [before |-> s.stake, after |-> post.stake,
           seats |-> s.seats, counts |-> IF ok THEN counts ELSE <<0,0>>]]

Transaction(kind, k) ==
  /\ s.phase = "tx" /\ s.txLeft > 0 /\ k \in Keys
  /\ CASE kind = "exit" -> k \in {s.seats[i] : i \in Seats} /\ k \notin s.exited
       [] kind = "register" -> k \notin s.issued /\ Empty \in {s.seats[i] : i \in Seats}
       [] kind = "topup" -> k \in s.issued /\ k \notin s.exited /\
            (k \in {s.seats[i] : i \in Seats} \/ Empty \in {s.seats[i] : i \in Seats})
       [] OTHER -> FALSE
  /\ LET vacant == {i \in Seats : s.seats[i] = Empty}
         seat == IF k \in {s.seats[i] : i \in Seats}
                 THEN CHOOSE i \in Seats : s.seats[i] = k
                 ELSE CHOOSE i \in vacant : \A j \in vacant : i <= j
         table == [s.seats EXCEPT ![seat] = IF kind = "exit" THEN Empty ELSE k]
         balances == [s.stake EXCEPT ![k] = IF kind = "register" THEN 2
                           ELSE IF kind = "topup" THEN @ + 1 ELSE @]
     IN s' = [s EXCEPT !.seats = table, !.stake = balances, !.txLeft = @ - 1,
          !.miss[seat] = IF kind = "exit" \/ s.seats[seat] = Empty THEN 0 ELSE @,
          !.issued = @ \cup {k}, !.exited = IF kind = "exit" THEN @ \cup {k} ELSE @,
          !.reused = @ \/ (kind = "topup" /\ k \in s.released /\ s.seats[seat] = Empty),
          !.snap = IF Fault = "early-snapshot" THEN Snapshot(s.h, table, balances) ELSE @]

Finish(m) ==
  /\ s.phase = "tx" /\ m \in {1, 4, 99}
  /\ LET expected == ChooseSet(s.snap, s.h, m)
         actual == IF Fault = "stale-candidate" /\ m # 99 /\
                    Total(s.snap.power) >= m /\ Members(s.snap.power) # {}
                   THEN s.snap.power ELSE expected
     IN s' = [s EXCEPT !.h = @ + 1, !.phase = "start",
          !.prev = s.queue[1],
          !.queue = IF Fault = "early-update" THEN <<actual,actual>> ELSE <<s.queue[2], actual>>,
          !.reference = <<s.reference[2],expected>>,
          !.decisionAudit = [actual |-> actual, expected |-> expected],
          !.failedFallback = @ \/ (s.callFailed /\ actual = Fallback)]
Next == (\E ok \in BOOLEAN, missing \in SUBSET Keys : Begin(ok, missing))
     \/ (\E kind \in {"exit", "register", "topup"}, k \in Keys : Transaction(kind, k))
     \/ (\E m \in {1,4,99} : Finish(m))
Spec == Init /\ [][Next]_vars
SnapshotBeforeTransactions == s.phase # "tx" \/ s.snap = s.boundary
MissesUseParentLive == s.countAudit.actual = s.countAudit.expected
CandidateFreshness == s.decisionAudit.actual = s.decisionAudit.expected
SeatLifecycle == /\ Cardinality({s.seats[i] : i \in Seats} \ {Empty}) =
                        Cardinality({i \in Seats : s.seats[i] # Empty})
                 /\ \A i \in Seats : s.seats[i] # Empty =>
                     (s.seats[i] \notin s.exited /\ s.stake[s.seats[i]] >= 1 /\ s.miss[i] < 4)
PenaltyBeforeRelease == LET a == s.penaltyAudit IN \A k \in Keys :
  a.after[k] = a.before[k] - (IF k \in {a.seats[i] : i \in Seats} THEN
    LET i == CHOOSE j \in Seats : a.seats[j] = k IN
    IF a.counts[i] > 0 /\ a.counts[i] % 2 = 0 THEN (a.before[k]+3) \div 4 ELSE 0
    ELSE 0)
PipelineDelay == s.queue = s.reference
Safety == PenaltyBeforeRelease /\ PipelineDelay /\ SnapshotBeforeTransactions /\ MissesUseParentLive /\ CandidateFreshness /\ SeatLifecycle
DenyReleaseReacquire == ~s.reused
DenyValidFailedCall == ~s.failedFallback
=============================================================================
