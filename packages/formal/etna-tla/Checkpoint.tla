---------------------------- MODULE Checkpoint ----------------------------
EXTENDS State

\* The parent anchor proves base. A changed anchor on X proves xHeight.
\* A stale proposal may show a target above the local tip. Hashes are symbolic.
Header(h, el, pin) == [height |-> h, el |-> el, pin |-> pin]
Unmatched == Header(0,"none",0)
ParentCut == Header(cfg.base, BlockAt(<<>>, cfg.base), 100)
Origin == Header(41, "e41", RecoveryBlock)
XCut == IF Recovered THEN Origin
        ELSE IF cfg.xHeight = cfg.base THEN
            IF KeyRestart THEN [ParentCut EXCEPT !.pin = 101] ELSE ParentCut
        ELSE Header(cfg.xHeight, CASE cfg.fault = "anchorEL" -> "other"
                                   [] cfg.xHeight = 42 -> EL(42,"X")
                                   [] OTHER -> "e41", 101)
Cut42(block) == IF block = "X" \/ cfg.sameAnchor THEN XCut ELSE c.candidate
Ancestor(cut, blocks) ==
    /\ cut.height <= 41 + Len(blocks)
    /\ cut.el = BlockAt(blocks, cut.height)
BadX == ~Ancestor(XCut, <<>>)
Within(h, cut) == h <= cut.height + cfg.limit

\* Slots 253/254 are available at the initial observation. For a newer
\* target the full record at the same finalized L1 block may still be absent.
Conflict(cut, blocks) ==
    cut.height <= 41 + Len(blocks) /\ ~Ancestor(cut, blocks)
\* The restart fixtures keep the old worker's match at 100. The same
\* checkpoint is proven by X at 101. The new worker starts at that pin.
NewCheckpoint ==
    [included |-> XCut, final |-> IF CheckpointVote \/ KeyRestart THEN ParentCut ELSE XCut,
     matched |-> ParentCut,
     lagged |-> FALSE, waitedForRecord |-> FALSE,
     revoked |-> FALSE, candidate |-> ParentCut, cuts |-> <<>>]
\* The joining app can still be serving a result from the previous L1
\* block. Other fixtures observe the new target at finalization.
TrustTarget == IF JoinRefresh THEN boot.observed ELSE c.final
EmptyRecord == [pin |-> 0, el |-> "", comet |-> <<>>]
SameLanding(a,b) == a.height = b.height /\ a.el = b.el
\* JoinRefresh stays in one generation. Its two L1 blocks may show
\* the same landing. Keep the source of the complete record distinct
\* from the latest block that confirmed the checkpoint.
RecordSource == IF boot.record.pin = ParentCut.pin THEN ParentCut ELSE c.included
Matched == ~c.revoked /\ TrustTarget # Unmatched /\ TrustTarget.height = c.matched.height
WorkerReady ==
    /\ Matched
    \* Admission separates the L1 write from the app's next observation.
    \* The launcher queries only this process's last known status.
    /\ s.phase = "live" \/
       ((s.phase \in {"checking","full"} \/ (JoinRefresh /\ s.phase = "joining"))
         /\ (Admission \/ inbox.generation = s.domain))

\* In JoinRefresh each pin identifies one fixed L1 view in this generation.
\* Keep the latest checkpoint seen at startup as a separate lower bound
\* (DATA-5.4-6, SYNC-9-5). A higher dual-hash match covers the earlier one.
SessionTarget ==
    CASE boot.session = ParentCut.pin -> ParentCut
      [] boot.session = c.included.pin -> c.included
      [] OTHER -> Unmatched
SessionCovered ==
    /\ SessionTarget # Unmatched
    /\ SameLanding(c.matched,SessionTarget) \/ c.matched.height > SessionTarget.height
Trusted == IF JoinRefresh THEN WorkerReady /\ SessionCovered ELSE WorkerReady

FinalizeLanding ==
    LET higher == c.included.height > c.final.height IN
    /\ higher \/ (JoinRefresh /\ SameLanding(c.final,c.included) /\ c.included.pin > c.final.pin)
    /\ c' = [c EXCEPT !.final = c.included,
              !.lagged = @ \/ (higher /\ Applied < c.included.height)]

\* SYNC-9-6a. For an already committed height, try_trust reads the
\* pinned record before checking local ancestry. Track one failed read per session.
Slot257(t) ==
    LET leaf == inbox.records[t.height].leaf
        wrongEL == cfg.fault = "recordEL" \/ (cfg.fault = "startEL" /\ Recovered)
        wrongComet == (cfg.fault = "comet" /\ t.height = 42)
                      \/ (cfg.fault = "originComet" /\ t.height = InitialStart)
                      \/ (cfg.fault = "restartComet" /\ s.stores # "running")
                      \/ (cfg.fault = "startComet" /\ Recovered)
    IN [pin |-> IF cfg.fault = "recordPin" THEN t.pin - 1 ELSE t.pin,
        el |-> IF wrongEL THEN EL(t.height,"other") ELSE leaf.el,
        comet |-> IF wrongComet THEN <<"comet",EL(t.height,"other")>> ELSE leaf.comet]
\* No local CometBFT block exists at a generation start. The original
\* switch writes a self-link and zero Comet hash. Recovery retains the
\* previous generation's landing and authenticates both of its hashes.
AtGenesis == c.final.height = InitialStart
AtStart == AtGenesis \/ (Recovered /\ c.final.height = Origin.height)
SwitchStart(record) ==
    /\ inbox.records[InitialStart].parent = InitialStart
    /\ inbox.records[InitialStart].generation = 0
    /\ record.el = JoinEL(InitialStart) /\ record.comet = <<>>
RetainedStart(record) ==
    /\ inbox.records[Origin.height].generation < s.domain
    /\ record.el = Origin.el /\ record.comet = <<"comet", Origin.el>>
CachedParent ==
    /\ JoinRefresh /\ c.final = c.included /\ SameLanding(ParentCut,c.final)
    /\ boot.record = Slot257(ParentCut)
CompareRecord(cut,record) ==
    LET local == BlockAt(f.blocks, cut.height) IN
    \* SYNC-9-7. A reply from another L1 block is a contradiction
    \* even if the returned hashes happen to agree with both chains.
    IF record.pin = cut.pin /\ record.el = local /\
       (IF AtGenesis THEN SwitchStart(record)
        ELSE IF AtStart THEN RetainedStart(record)
        ELSE record.comet = <<"comet", local>>)
    THEN c' = [c EXCEPT !.matched = cut]
    ELSE c' = [c EXCEPT !.revoked = TRUE]
ReadRecord ==
    /\ ~JoinRefresh
    /\ ~Reopened \/ c.final = c.included
    /\ ~c.revoked /\ c.final.height > c.matched.height
    /\ Applied >= c.final.height
    \* An unavailable record yields no data. Remember the first miss
    \* for reachability. Further misses stutter until a reply arrives.
    /\ \/ ~c.waitedForRecord /\ c' = [c EXCEPT !.waitedForRecord = TRUE]
       \/ CompareRecord(c.final, Slot257(c.final))

\* Select a newer finalized anchor for a fresh proposal when the inherited
\* checkpoint no longer serves. Once voting starts the proposal is fixed.
Adopt ==
    /\ IF AtSnapshotLimit THEN Trusted /\ f.seats.votes = 0
       ELSE /\ Decided < VoteEnd
            /\ IF Decided = 41 THEN p.round = 1 /\ p.second = {} /\ p.retry = "none"
               ELSE f.votes[Decided + 1] = {}
    /\ ~Within(Decided + 1, c.candidate)
    /\ c.final.height > c.candidate.height /\ Ancestor(c.final, chain)
    /\ c' = [c EXCEPT !.candidate = c.final]

\* Keep the proof carried by each decided block for later application.
\* check_trust_candidate checks a pending target at that exact height,
\* even when slot 257 is still missing. Later blocks do not repeat it.
Track ==
    \* Only the commit-refresh envelope carries the landing at 42.
    \* Handover keeps the parent's anchor like the earlier blocks.
    IF CommitRefresh /\ Decided' = 45 /\ Decided = 44 THEN
        c' = [c EXCEPT !.cuts = Append(@, c.included)]
    ELSE IF Decided' > Decided THEN
        LET cut == IF Decided' = 42 THEN Cut42(Decision') ELSE c.candidate
        IN c' = [c EXCEPT !.cuts = Append(@, cut), !.candidate = cut]
    ELSE IF Applied' > Applied THEN
        c' = [c EXCEPT !.revoked = @ \/ (c.final.height = Applied' /\ Conflict(c.final, f'.blocks))]
    ELSE UNCHANGED c

\* Independent bounds use the checkpoint of each individual block.
CheckpointSafety ==
    /\ cfg.limit \in 1..262144
    /\ c.matched.height <= c.final.height /\ c.final.height <= c.included.height
    /\ c.candidate.height <= c.final.height
    /\ Len(c.cuts) = Len(chain)
    /\ \A i \in 1..Len(c.cuts) :
        LET cut == c.cuts[i] IN
          /\ cut.height \in cfg.base..(40 + i)
          /\ cut.el = BlockAt(chain, cut.height)
          /\ (41 + i) - cut.height <= cfg.limit
          /\ i > 1 => c.cuts[i-1].height <= cut.height
    /\ p.alert <=> (CheckpointVote /\ p.stage = "voted" /\
                     (cfg.xHeight > 41 \/ cfg.fault = "anchorEL"))
    /\ p.alert => p.first.value = "nil"
    /\ c.revoked => cfg.fault # "none"
    /\ cfg.fault = "originComet" => ~Trusted /\ ~Matched
    /\ cfg.fault = "anchorEL" /\ c.final = XCut => ~Trusted
    /\ cfg.fault = "latestEL" /\ c.lagged /\ Applied >= 42 => c.revoked
    /\ c.matched.height >= 42 => cfg.fault = "none"
    /\ WorkerReady => c.matched.height = TrustTarget.height /\ Applied >= TrustTarget.height
    /\ c.matched.height = c.final.height =>
         c.matched.pin = c.final.pin \/ (c.matched = ParentCut /\ CachedParent)
    /\ KeyRestart /\ s.stores = "same" /\ ~(Boundary /\ c.final.height \in 42..43) =>
         /\ c.final.pin = view.finalized /\ c.final.pin = 101
         /\ c.final = c.cuts[1] /\ c.final.height = cfg.base

SignedByA ==
    \/ p.precommit # p'.precommit
    \/ s.prepare45 # s'.prepare45
    \/ s.vote45 # s'.vote45 \/ s.precommit45 # s'.precommit45
    \/ w.vote # w'.vote \/ w.precommit # w'.precommit
    \/ ~Nil44 /\ Nil44'
    \/ p.first.value # p'.first.value \/ p.retry # p'.retry
    \/ \E h \in 43..VoteEnd : f.afterDecision[h] = "none" /\ f'.afterDecision[h] = "nil"
    \/ \E h \in 43..VoteEnd : "A" \in (f.votes'[h] \ f.votes[h])
    \/ \E h \in 43..VoteEnd : "A" \in (f'.precommits[h] \ f.precommits[h])
CheckpointOrder ==
    /\ SignedByA =>
         \/ ~c.revoked /\ s.phase = "live"
         \/ /\ ShutdownRace /\ s.phase = "halted" /\ s.launch = "installed"
            /\ c.revoked /\ s.verdict45 = "accept" /\ s'.launch = "installed"
            /\ UNCHANGED <<p, w, f, chain, c, s.step, s.prepare45, s.verdict45>>
            /\ \/ s.vote45 = "none" /\ s'.vote45 = "block" /\ UNCHANGED s.precommit45
               \/ s.vote45 = "block" /\ s.precommit45 = "none" /\ s'.precommit45 = "block"
                  /\ UNCHANGED s.vote45
    /\ Admission /\ inbox.generation # s.domain =>
         /\ UNCHANGED c.final
         /\ Reopened = Reopened' => UNCHANGED <<c.matched, c.waitedForRecord>>
    /\ c.revoked => c'.revoked
    /\ c'.final.height >= c.final.height
    /\ c.final # c'.final => c'.final = c.included /\ UNCHANGED c.revoked
    /\ Applied' > Applied /\ Applied' # c.final.height => UNCHANGED c.revoked
    /\ ~c.waitedForRecord /\ c'.waitedForRecord => UNCHANGED <<c.matched, c.final, c.revoked>>
    /\ cfg.fault = "recordPin" /\ ReadRecord /\ UNCHANGED c.waitedForRecord =>
         c'.revoked /\ UNCHANGED c.matched
    /\ ~c.lagged /\ c'.lagged => Applied < c'.final.height
    /\ c.matched # c'.matched =>
         IF c'.matched = Unmatched
         THEN CASE JoinRefresh ->
                     /\ boot'.oddResume # boot.oddResume /\ boot'.resumeAt = Applied
                     /\ UNCHANGED <<s,c.final,c.included,Applied>>
                [] HaltedJoin ->
                     /\ s.phase = "full" /\ UNCHANGED s
                     /\ boot.stage = "done" /\ boot'.stage = "reopened"
                     /\ Applied = Decided /\ UNCHANGED <<c.final.height,c.final.el,c.included,boot.root>>
                     /\ c'.final.pin > c.final.pin
                [] OTHER -> s.phase = "live" /\ s'.phase = "checking" /\ s'.stores # s.stores
         ELSE /\ c'.matched = c.final
                 \/ (JoinRefresh /\ c'.matched = ParentCut /\ boot'.record = Slot257(ParentCut))
              /\ Applied >= c'.matched.height /\ c'.matched.height > c.matched.height
    /\ c'.candidate # c.candidate /\ Decided = Decided' =>
         /\ c'.candidate = c.final
         /\ CASE Decided = 41 -> p.round = 1 /\ p.retry = "none" /\ p.second = {}
              [] AtSnapshotLimit -> Trusted /\ f.seats.votes = 0 /\ c.final.height = Applied + 1 - cfg.limit
              [] OTHER -> Decided < VoteEnd /\ f.votes[Decided + 1] = {}
    /\ p'.retry = "Y" /\ p.retry # "Y" => 42 <= Cut42("Y").height + cfg.limit
    /\ SubSeq(c.cuts', 1, Len(c.cuts)) = c.cuts
    /\ \A h \in 43..VoteEnd :
         /\ f.votes'[h] # f.votes[h] => h - c.candidate.height <= cfg.limit
         /\ Decided' = h /\ Decided < h => c'.cuts[h-41] = c.candidate

CheckpointProgress ==
    /\ (cfg.xHeight > 41 \/ cfg.fault = "anchorEL") ~> (p.alert \/ c.revoked)
    /\ \A h \in 42..44 :
         (Decided >= h /\ f.gate = "confirmed" /\ f.ready /\ (~KeyScenario \/ SelectionReady))
           ~> (Applied >= h)
============================================================================
