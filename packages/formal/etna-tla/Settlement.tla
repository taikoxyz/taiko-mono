---------------------------- MODULE Settlement ----------------------------
EXTENDS Checkpoint, RecoveryRules

\* Retain records from 40 onward and the joining node's earlier checkpoint.
\* inbox holds L1 state. jobs tracks work outside the contract.
Frontier == c.included.height
Leaf(h, el) == [height |-> h, el |-> el, comet |-> <<"comet", el>>]
Signal(tip) == [height |-> tip.height, el |-> tip.el, root |-> <<"root", tip.el>>]
InitialRecords ==
    CASE ~Joining -> 40..Frontier
      [] Joining /\ ~AtTip -> (IF cfg.join = "unretained" THEN 40 ELSE 39)..Frontier
      [] cfg.join = "shallow" -> {33,41}
      \* Both fixtures retain 39. Only one links to it from the tip.
      [] cfg.join \in {"between","linked"} -> {39,41}
      [] OTHER -> {Frontier}
InitialParent(h) ==
    IF h = InitialStart THEN h
    ELSE IF ~AtTip THEN h - 1
    ELSE CASE cfg.join = "shallow" /\ h = 41 -> 33
           [] cfg.join = "between" /\ h = 41 -> 38
           [] cfg.join = "linked" /\ h = 41 -> 39
           [] cfg.join = "tip" -> 40
           [] OTHER -> InitialStart
InitialInbox ==
    [generation |-> 0, start |-> InitialStart, nonce |-> 0,
     records |-> [h \in InitialRecords |->
         [parent |-> InitialParent(h), generation |-> 0,
          leaf |-> IF h = InitialStart THEN [Leaf(h,JoinEL(h)) EXCEPT !.comet = <<>>]
                   ELSE Leaf(h, CASE h = Frontier -> c.included.el
                             [] h = 39 -> JoinEL(h)
                             [] h = 33 -> "e33"
                             [] OTHER -> BlockAt(<<>>,h))]],
     signal |-> Signal(Leaf(Frontier, c.included.el))]
InitialJobs ==
    [saved |-> <<>>, sent |-> <<>>, test |-> "none", result |-> "pending",
     auth |-> "pending", expired |-> FALSE]

\* Symbolic proof statement. payload represents the ordered content of
\* the blobs for the full interval, independent of the current frontier.
\* latestEL and landedComet supply an external history for comparison
\* with the local chain. Both differences are in the authenticated packet.
Cut(h) ==
    LET local == Leaf(h, BlockAt(chain,h))
    IN CASE cfg.fault = "latestEL" /\ h = 42 -> Leaf(h, EL(h,"other"))
         [] cfg.fault = "landedComet" /\ h = 42 ->
              [local EXCEPT !.comet = <<"comet", EL(h,"other")>>]
         [] OTHER -> local
Packet(lo,hi) ==
    [generation |-> s.domain,
     parent |-> IF FromSwitch /\ lo = InitialStart THEN [Cut(lo) EXCEPT !.comet = <<>>]
                ELSE Cut(lo),
     tip |-> Cut(hi),
     leaves |-> [i \in 1..(hi-lo-1) |-> Cut(lo+i)],
     payload |-> [i \in 1..(hi-lo) |-> Cut(lo+i).el]]

\* LAND-6.1. The proof authenticates the original packet. The verifier
\* also binds the execution generation and the stored parent hashes.
VerdictFor(proof, tx, writable, height, ledger) ==
    LET lo == tx.parent.height
        hi == tx.tip.height
    IN IF hi <= height THEN "settled"
           ELSE IF lo < ledger.start \/ lo > height THEN "range"
           ELSE IF lo \notin DOMAIN ledger.records THEN "missing"
           ELSE IF Len(tx.leaves) # hi-lo-1 THEN "count"
           ELSE IF height > lo /\ tx.leaves[height-lo] # ledger.records[height].leaf
                THEN "frontier"
           ELSE IF proof.generation # ledger.generation
                   \/ proof.parent # ledger.records[lo].leaf \/ proof # tx THEN "proof"
           ELSE IF ~writable THEN "signal"
           ELSE "ok"

VerdictAtL1(proof, tx, writable) == VerdictFor(proof, tx, writable, Frontier, inbox)

\* A pending estimate can see the effect of a queued landing without
\* changing the stored records or advancing the included checkpoint.
AfterLanding(tip) ==
    LET h == tip.height
        entry == [parent |-> Frontier, generation |-> inbox.generation, leaf |-> tip]
    IN [inbox EXCEPT !.signal = Signal(tip),
           !.records = [i \in DOMAIN @ \cup {h} |-> IF i = h THEN entry ELSE @[i]]]

\* The two transactions in one L1 block share a pin.
SettleAtPin(tip, pin) ==
    /\ inbox' = AfterLanding(tip)
    /\ c' = [c EXCEPT !.included = Header(tip.height, tip.el, pin)]

Settle(tip) == SettleAtPin(tip, 102 + (tip.height - 41))

\* Other landers can act while the saved proof waits. The older sync and
\* height-limit fixtures also submit through this path, with one tip in flight.
SubmitFresh(h) ==
    LET tx == Packet(Frontier,h)
    IN /\ VerdictAtL1(tx,tx,TRUE) = "ok"
       /\ Settle(tx.tip) /\ UNCHANGED jobs
Include ==
    /\ c.final = c.included
    \* Advance by one at each full suffix in the staking fixture.
    /\ Boundary => (AtSnapshotLimit \/ PendingStakeSwitch) /\ Frontier + cfg.limit = Decided
    \* Both applications finish each suffix before the next inclusion.
    /\ RosterRun => Applied = Decided /\ Frontier + cfg.limit = Applied
    /\ Admission => s.launch \in {"requested","written"} /\ inbox.generation = 0
    \* A peer can land the already decided tip while an empty home
    \* waits for its own finalized L1 to catch up to the imported EL.
    /\ Decided >= 42 \/ (p.round = 1 /\ ~Within(42, XCut))
       \/ (cfg.join = "ahead" /\ boot.stage = "awaitL1")
    /\ LET h == IF Joining \/ Boundary \/ RosterRun THEN Frontier + 1
                ELSE IF Decided <= cfg.landTo THEN Decided ELSE cfg.landTo
       IN h > Frontier /\ h <= cfg.landTo /\ h <= Decided /\ SubmitFresh(h)
Prepare ==
    /\ cfg.batch # "none" /\ Decided = 44 /\ jobs.saved = <<>>
    /\ \E lo \in IF cfg.batch = "race" THEN {40,41} ELSE {41},
          hi \in IF cfg.batch = "race" THEN {44} ELSE {43,44} :
         jobs' = [jobs EXCEPT !.saved = <<Packet(lo,hi)>>]
    /\ UNCHANGED <<inbox,c>>
\* An independent lander can package the old committed prefix even if
\* the worker has since stopped. The statement keeps the chain's domain.
Prepare45 ==
    /\ CommitRefresh /\ ~Replay45 /\ Applied = 45 /\ jobs.saved = <<>>
    /\ jobs' = [jobs EXCEPT !.saved = <<Packet(42,45)>>]
    /\ UNCHANGED <<inbox, c>>
Compete ==
    /\ cfg.batch = "overlap" /\ jobs.saved # <<>> /\ jobs.result = "pending"
    /\ \E h \in (Frontier+1)..Decided : SubmitFresh(h)

\* One submission slot. Besides the saved job and delivery errors,
\* allow a different certificate with a wrong or unwritten parent.
Trials ==
    IF CommitRefresh THEN {"original"} ELSE
    {"original","writeFailure"}
    \cup (IF cfg.batch = "overlap" /\ Frontier = 41
          THEN {"parentComet","interior"} ELSE {})
    \cup (IF cfg.batch = "overlap" /\ Frontier \in 42..43
             /\ Frontier < jobs.saved[1].tip.height
          THEN {"wrongEL","wrongComet","suffix","short"} ELSE {})
    \cup (IF cfg.batch = "overlap" /\ Frontier = 43 /\ 42 \notin DOMAIN inbox.records
          THEN {"gap"} ELSE {})
Certificate(trial) ==
    CASE trial = "gap" -> Packet(42,44)
      [] trial = "parentComet" -> [jobs.saved[1] EXCEPT !.parent.comet = <<"comet","other">>]
      [] OTHER -> jobs.saved[1]
Delivery(proof, trial) ==
    LET i == Frontier - proof.parent.height
        other == <<0,IF Frontier = 43 THEN 45 ELSE "other">>
    IN CASE trial = "interior" -> [proof EXCEPT !.leaves[1].el = <<0,"other">>]
         [] trial = "wrongEL" -> [proof EXCEPT !.leaves[i].el = other]
         [] trial = "wrongComet" -> [proof EXCEPT !.leaves[i].comet = <<"comet",other>>]
         [] trial = "short" -> [proof EXCEPT !.leaves = Tail(@)]
         [] trial = "suffix" -> [proof EXCEPT !.payload = SubSeq(@,i+1,Len(@))]
         [] OTHER -> proof
SubmitSaved ==
    /\ jobs.saved # <<>> /\ jobs.result = "pending"
    /\ \E trial \in Trials :
         LET proof == Certificate(trial)
             tx == Delivery(proof,trial)
             result == VerdictAtL1(proof,tx,trial # "writeFailure")
         IN /\ jobs' = [jobs EXCEPT !.sent = <<tx>>, !.test = trial, !.result = result]
            /\ IF result = "ok" THEN Settle(tx.tip) ELSE UNCHANGED <<inbox,c>>

\* One authorization with nonce 0. The race holds it until the old packet
\* exists. The join fixture allows recovery while catching up to 42.
AuthorizedHeight == IF Admission THEN AdmissionStart ELSE IF Joining THEN 42 ELSE 41
Recover ==
    /\ jobs.auth = "pending"
    /\ (cfg.exercise = "generation" /\ Applied >= 43)
       \/ (Admission /\ AdmissionStart = 40 /\ s.launch \in {"requested","written"} /\ Frontier = 40)
       \* Recovery at 42 leaves the signed proposal's earlier L1 anchor intact.
       \/ (ProposalRefresh /\ s.prepare45 = "envelope"
           /\ (s.phase = "live" \/ (Reopened /\ s.phase = "checking"))
           /\ IF CommitRefresh THEN Frontier \in {42,45}
              ELSE Frontier = 42 /\ s.vote45 = "none")
       \/ (cfg.batch = "race" /\ jobs.saved # <<>> /\ Applied = 44)
       \/ (cfg.join = "capable" /\ boot.root.height = ImportHeight
           /\ c.final.height = 42 /\ Applied < 41)
    /\ LET result == RecoveryResult(Frontier,AuthorizedHeight,inbox.nonce,0,jobs.expired)
       IN /\ jobs' = [jobs EXCEPT !.auth = result]
          /\ IF result = "recovered"
             THEN inbox' = AdvanceGeneration(inbox,Frontier)
             ELSE UNCHANGED inbox
    /\ UNCHANGED c
Expire ==
    /\ cfg.batch = "race" /\ jobs.saved # <<>> /\ ~jobs.expired /\ jobs.auth = "pending"
    /\ jobs' = [jobs EXCEPT !.expired = TRUE] /\ UNCHANGED <<inbox,c>>
Invalidate ==
    /\ cfg.batch = "race" /\ jobs.saved # <<>> /\ inbox.nonce = 0
    /\ jobs.auth = "pending"
    /\ inbox' = CancelNonce(inbox) /\ UNCHANGED <<c,jobs>>
ResumeLanding ==
    /\ cfg.batch = "race" /\ Recovered /\ Applied = 44 /\ Frontier = 41
    /\ SubmitFresh(42)
SettlementWork ==
    \/ Include \/ Prepare \/ Prepare45 \/ Compete \/ SubmitSaved \/ ResumeLanding
    \/ Recover \/ Expire \/ Invalidate

\* Read back the actual records and SignalService output. A jump past 42
\* must not create a landing there. Existing records survive recovery.
SettlementSafety ==
    /\ inbox.generation \in 0..1 /\ inbox.nonce \in inbox.generation..1
    /\ (inbox.generation = 1) <=> (jobs.auth = "recovered")
    /\ inbox.start = IF inbox.generation = 1 THEN AuthorizedHeight ELSE InitialStart
    /\ Frontier \in DOMAIN inbox.records /\ c.final.height \in DOMAIN inbox.records
    /\ inbox.records[c.final.height].leaf.el = c.final.el
    /\ inbox.records[Frontier].leaf.el = c.included.el
    /\ inbox.signal = [height |-> Frontier, el |-> c.included.el,
                       root |-> <<"root",c.included.el>>]
    /\ inbox.generation = 1 /\ Frontier = 42 /\ Frontier > inbox.start =>
         /\ inbox.records[42].leaf.el = <<1,"X">>
         /\ inbox.records[42].leaf.comet = <<"comet",<<1,"X">>>>
    /\ jobs.test \in {"original","writeFailure"} => jobs.sent = jobs.saved
    /\ CommitRefresh /\ inbox.generation = 1 => Frontier = 42
    /\ CommitRefresh /\ Frontier = 45 =>
         /\ jobs.result = "ok" /\ inbox.records[45].parent = 42
         /\ inbox.generation = 0 /\ Applied = 45
    /\ jobs.saved # <<>> =>
         LET proof == jobs.saved[1]
             lo == proof.parent.height
             hi == proof.tip.height
         IN /\ proof.generation = 0
            /\ IF CommitRefresh THEN lo = 42 /\ hi = 45 /\ Applied = 45
               ELSE lo \in 40..41 /\ hi \in 43..44
            /\ proof.payload = SubSeq(<<"e41",<<0,"X">>,<<0,43>>,<<0,44>>,<<0,45>>>>,lo-39,hi-40)
            /\ Len(proof.leaves) = hi-lo-1
            /\ \A i \in 1..Len(proof.leaves) :
                 proof.leaves[i] = Leaf(lo+i,proof.payload[i])
    /\ \A h \in DOMAIN inbox.records :
         LET r == inbox.records[h] IN
           /\ h <= Frontier /\ r.leaf.height = h
           /\ IF h = InitialStart
              THEN r.parent = h /\ r.generation = 0 /\ r.leaf.comet = <<>>
              ELSE r.parent \in InitialStart..(h-1) /\ r.leaf.comet # <<>>
           /\ h > 40 /\ ~AtTip => r.parent \in DOMAIN inbox.records
           /\ IF cfg.join = "between" /\ h = 41 THEN r.parent = 38
              ELSE \A k \in DOMAIN inbox.records : k < h => k <= r.parent
           /\ cfg.join = "linked" /\ h = 41 => r.parent = 39 /\ r.parent \in DOMAIN inbox.records
           /\ h > cfg.xHeight =>
                /\ h <= Decided
                /\ r.generation = IF h <= inbox.start THEN 0 ELSE inbox.generation
                /\ IF CheckpointExit /\ h = 42
                   THEN /\ r.leaf.el = BlockAt(f.blocks,h)
                        /\ r.leaf.comet # <<"comet",BlockAt(f.blocks,h)>>
                        /\ Slot257(c.included) =
                             [pin |-> c.included.pin, el |-> r.leaf.el, comet |-> r.leaf.comet]
                   ELSE r.leaf.comet = <<"comet",r.leaf.el>>
                /\ cfg.fault # "latestEL" => r.leaf.el = BlockAt(chain,h)

\* Independent expected outcomes for this finite set of submissions.
Expected(trial) ==
    LET proof == jobs.saved[1] IN
    IF CommitRefresh THEN IF inbox.generation = 1 THEN "proof" ELSE "ok"
    ELSE IF trial = "gap" THEN "missing"
    ELSE IF Frontier >= proof.tip.height THEN "settled"
    ELSE IF inbox.generation = 1 /\ proof.parent.height = 40 THEN "range"
    ELSE IF inbox.generation = 1 /\ Frontier = 42 THEN "frontier"
    ELSE IF trial = "short" THEN "count"
    ELSE IF trial \in {"wrongEL","wrongComet"} THEN "frontier"
    ELSE IF inbox.generation = 1 \/ trial \in {"suffix","parentComet","interior"} THEN "proof"
    ELSE IF trial = "writeFailure" THEN "signal"
    ELSE "ok"
SettlementOrder ==
    /\ Frontier' >= Frontier /\ inbox'.nonce >= inbox.nonce
    /\ \A h \in DOMAIN inbox.records : inbox'.records[h] = inbox.records[h]
    /\ IF Frontier' > Frontier
       THEN /\ DOMAIN inbox'.records = DOMAIN inbox.records \cup {Frontier'}
            /\ inbox'.records[Frontier'].parent = Frontier
            /\ UNCHANGED <<inbox.generation,inbox.start,inbox.nonce,c.final,c.matched>>
       ELSE UNCHANGED <<inbox.records,inbox.signal>>
    /\ jobs.saved # <<>> => UNCHANGED jobs.saved
    /\ jobs'.result # jobs.result =>
         /\ jobs.result = "pending" /\ jobs'.result = Expected(jobs'.test)
         /\ IF jobs'.result = "ok"
            THEN /\ jobs'.sent = jobs.saved /\ Frontier' = jobs.saved[1].tip.height
                 /\ inbox'.records[Frontier'].leaf = jobs.saved[1].tip
            ELSE UNCHANGED <<inbox,c>>
    /\ jobs'.auth # jobs.auth =>
         /\ jobs.auth = "pending" /\ UNCHANGED c
         /\ (jobs'.auth = "moved") <=> (Frontier # AuthorizedHeight)
         /\ (jobs'.auth = "cancelled") <=> (Frontier = AuthorizedHeight /\ inbox.nonce # 0)
         /\ (jobs'.auth = "expired") <=> (Frontier = AuthorizedHeight /\ inbox.nonce = 0 /\ jobs.expired)
         /\ IF jobs'.auth = "recovered"
            THEN inbox'.nonce = inbox.nonce + 1 /\ inbox'.generation = inbox.generation + 1
            ELSE UNCHANGED inbox
============================================================================
