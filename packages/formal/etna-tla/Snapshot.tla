----------------------------- MODULE Snapshot -----------------------------
EXTENDS Misses

\* STAKE-4.2-7/7a. This input projection uses absolute L2 heights.
\* The interrupted schedules have a first full store at 124. Amounts in this
\* fixture are exact multiples of vp_unit. The anchored minimum is 12.
\* Repeat the four schedules with no interruption or a cut at 128 or 137.
SnapshotMode == IF SixNodes THEN cfg.rotation
                ELSE IF Boundary THEN 7 + ((cfg.rotation - 7) % 4) ELSE 0
\* Keep genesis and the first store explicit. Model height 41 represents
\* checkpoint 124, 240 or 368 in the three windows.
Absolute(h) ==
    IF h \in {0,1} THEN h
    ELSE h + (CASE SeatTurnover \/ MissRelease \/ MissRetry -> 199
                [] SeatRefresh \/ MissReturn -> 327 [] OTHER -> 83)
BlockStartSucceeds(h) ==
    IF SixNodes THEN TRUE
    ELSE CASE h = 128 -> SnapshotMode = 7
      [] h = 129 -> SnapshotMode # 9
      [] h = 130 -> SnapshotMode # 10
      [] OTHER -> TRUE

\* Transactions in 127 replace two seats. A third member joins in 128.
\* Neither transaction can affect the block-start call of its own block.
AtBlockStart(h) ==
    IF StakeSwitch THEN
        IF h < 128 THEN [members |-> 0, stake |-> 0] ELSE [members |-> 7, stake |-> 8]
    ELSE CASE h <= 127 -> [members |-> 2, stake |-> 12]
      [] h = 128 -> [members |-> 5, stake |-> 10]
      [] OTHER -> [members |-> 3, stake |-> 18]

\* STAKE-4.1-14d/23a. Track one of four occupied seats. Both holders
\* stake two units, so the key must be compared independently of the sum.
OriginalBonds == [members |-> 7, stake |-> 8]
OpenSeat == [members |-> 9, stake |-> 6]
ReplacedBond == [members |-> 8, stake |-> 8]
ExitAt ==
    CASE cfg.rotation \in {29,32} -> 253
      [] cfg.rotation \in {30,33} -> 254
      [] cfg.rotation \in {31,34} -> 256
SeatTransactions(post, h) ==
    CASE h = ExitAt /\ post.live = OriginalBonds ->
             [post EXCEPT !.live = OpenSeat, !.exitAt = h]
      [] h = ExitAt + 2 /\ post.live = OpenSeat ->
             [post EXCEPT !.live = ReplacedBond]
      [] OTHER -> post

BlockStart(old,h) ==
    IF ~BlockStartSucceeds(h) THEN old
    ELSE WriteSeats(old,h,IF SeatWindow THEN old.live ELSE AtBlockStart(h),FALSE)
AdvancePost(old,h) ==
    LET start == BlockStart(old,h)
    IN IF SeatWindow THEN SeatTransactions(start,h) ELSE start
PostState(h,late) ==
    IF MissWindow THEN MissPost(f.seats.post,h,f.seats.last,late)
    ELSE AdvancePost(f.seats.post,h)

\* Rebuild the second prefix with the same steps. Only the exit, the
\* registration and the full store affect membership. For exits at 254 or
\* 256 the full store coincides with one of those transactions.
BeforeExit ==
    [height |-> 243, full |-> 128, seats |-> OriginalBonds,
     live |-> OriginalBonds, exitAt |-> 0]
BeforeRefresh ==
    LET exited == AdvancePost(BeforeExit,ExitAt)
        joined == AdvancePost(exited,ExitAt+2)
        stored == IF ExitAt+2 < 256 THEN AdvancePost(joined,256) ELSE joined
    IN AdvancePost(stored,371)
InitialPost ==
    IF SeatRefresh THEN BeforeRefresh
    ELSE IF SeatTurnover THEN BeforeExit
    ELSE IF Boundary THEN
        LET first == Absolute(InitialStart) + 1
        IN [height |-> IF StakeSwitch THEN 127 ELSE 126,
            full |-> first, seats |-> AtBlockStart(first)]
    ELSE 0

\* Six-node fixtures measure stake in minimum-bond units. 9 denotes the maximum
\* uint256 sentinel, not a finite stake. The rule travels with the L1 pin
\* of the block being applied, even if the observer already knows a later one.
InitialMinimum == 7
MinimumAt(cut) ==
    IF ~SixNodes THEN 12
    ELSE IF MissWindow THEN 7000
    ELSE IF SeatWindow THEN InitialMinimum
    ELSE CASE cut.height = 41 -> InitialMinimum
      [] cut.height = 42 -> IF cfg.rotation = 27 THEN 9 ELSE 8
      [] OTHER -> IF cfg.rotation = 27 THEN 8 ELSE 9

\* A stale or underfunded snapshot is unusable. Zero selects fallback.
CandidateAt(post,h,minimum) ==
    IF post.height = h /\ minimum # 9 /\ post.seats.stake >= minimum
    THEN post.seats.members ELSE 0
BoundaryCandidate(post,h) == CandidateAt(post,h,MinimumAt(c.cuts[h - Absolute(41)]))

\* At 256 the stored record sees the parent, including a registration in
\* 255 but excluding either an exit or a registration in 256 itself.
TurnoverSafety(post,h) ==
    /\ post.height = h /\ post.full = (h \div 128) * 128
    /\ post.exitAt = IF h < ExitAt THEN 0 ELSE ExitAt
    /\ post.live = CASE h < ExitAt -> OriginalBonds
                     [] h \in ExitAt..(ExitAt+1) -> OpenSeat
                     [] OTHER -> ReplacedBond
    /\ post.seats = CASE h < 256 -> OriginalBonds
                      [] h >= 384 -> ReplacedBond
                      [] h \in 256..383 -> CASE ExitAt = 253 -> ReplacedBond
                                             [] ExitAt = 254 -> OpenSeat
                                             [] ExitAt = 256 -> OriginalBonds

SnapshotSafety(committed) ==
    Boundary /\ Applied >= 44 =>
        LET post == f.seats.post
            h == Absolute(committed)
            due == CASE SnapshotMode = 7 \/ StakeSwitch -> 128
                     [] SnapshotMode = 9 -> 130 [] OTHER -> 129
        IN /\ Absolute(inbox.start) = IF SixNodes THEN 0 ELSE 123
           /\ inbox.records[40].leaf.el = "e40"
           /\ inbox.records[41].parent = 40
           /\ SixNodes => inbox.records[40].parent < 40 /\ inbox.records[40].leaf.comet # <<>>
           /\ cfg.limit = 12 /\ Decided <= BoundaryTip
           /\ c.included.height \in 41..cfg.landTo
           /\ \A n \in 42..c.included.height :
                /\ committed >= n + 11 \/ (PendingStakeSwitch /\ n = 43)
                /\ inbox.records[n].parent = n-1
                /\ inbox.records[n].leaf.el = BlockAt(f.blocks,n)
           /\ \A cut \in {c.included,c.final,c.matched,c.candidate} :
                cut.height > 41 => cut.pin = cut.height + 61
           /\ c.candidate # XCut =>
                /\ Applied >= 53 /\ c.candidate.height \in 42..cfg.landTo
                /\ c.candidate.height <= c.matched.height
           /\ AtSnapshotLimit /\ c.candidate = c.cuts[Applied-41] => f.seats.votes = 0
           /\ \A n \in 54..Decided :
                /\ c.cuts[n-41] = Header(n-12,BlockAt(chain,n-12),n+49)
                /\ c.matched.height >= n-12
           /\ Decided >= 54 /\ Decided > committed =>
                \/ c.cuts[Decided-41] = c.final /\ Trusted
                \/ PendingStakeSwitch /\ c.final.height = 43 /\ c.cuts[13].height = 42
           /\ Applied >= 53 =>
                /\ Absolute(c.cuts[Applied-41].height) = Absolute(Applied) - 12
                /\ Applied - c.cuts[Applied-41].height = cfg.limit
                /\ Within(Applied,c.cuts[Applied-41])
                /\ ~Within(Applied+1,c.cuts[Applied-41])
           /\ IF MissWindow THEN MissSafety(post,h)
              ELSE IF SeatWindow THEN TurnoverSafety(post,h)
              ELSE /\ post.full = IF h < due THEN (IF StakeSwitch THEN 1 ELSE 124) ELSE due
                   /\ post.height = CASE h < due -> 127
                                      [] h = 130 /\ SnapshotMode = 10 -> 129 [] OTHER -> h
                   /\ post.seats = AtBlockStart(post.full)
============================================================================
