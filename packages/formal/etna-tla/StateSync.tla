---------------------------- MODULE StateSync ----------------------------
EXTENDS Settlement, Finalization

\* The published root, app state, Comet stores and private validator have
\* separate lifetimes. Zero denotes an uninstalled app / absent publication.
EmptyRoot == [height |-> 0, pin |-> 0, domain |-> 0, el |-> "", comet |-> <<>>]
NewBoot ==
    [stage |-> IF Joining THEN "start" ELSE "done", head |-> ImportHeight,
     prefix |-> IF Joining THEN 0 ELSE 41, root |-> EmptyRoot,
     baseHash |-> "", published |-> 0, session |-> 0, oddResume |-> FALSE, resumeAt |-> 0,
     observed |-> Unmatched, record |-> EmptyRecord, paused |-> FALSE,
     store |-> "empty", oldest |-> 0, crash |-> "none", headers |-> <<>>,
     appSet |-> 0, first |-> <<>>, author |-> "unknown"]
\* Common committed prefix. The two fixtures differ in signer readiness.
Committed44 ==
    /\ p = [NewProposal EXCEPT !.stage = "sync", !.peer = "X"]
    /\ chain = <<"X",43,44>>
    /\ f = [NewFinalization EXCEPT !.blocks = chain, !.received = "X", !.gate = "confirmed",
            !.votes[43] = {"B"}, !.precommits[43] = {"B"},
            !.votes[44] = {"A"}, !.precommits[44] = {"A"}]
\* For this sole validator, the saved precommit is also the seen commit.
FirstVoteInit ==
    /\ Committed44
    /\ s = [NewSigner EXCEPT !.phase = "checking", !.stores = "rebuilt",
            !.launch = "observer", !.step[0] = 2, !.restartStep = 2]
    /\ c = [NewCheckpoint EXCEPT !.matched = Unmatched,
            !.cuts = <<ParentCut,ParentCut,ParentCut>>]

\* Enter at absolute height 127, 243 or 371 with the fallback list available.
\* Earlier votes and checkpoint cuts are outside the observation.
StakeInit ==
    /\ Committed44
    /\ s = [NewSigner EXCEPT !.stores = "same", !.step[0] = 2, !.restartStep = 2]
    /\ c = [NewCheckpoint EXCEPT !.cuts = <<ParentCut,ParentCut,ParentCut>>]

SyncInit ==
    /\ p = [NewProposal EXCEPT !.stage = "sync", !.peer = IF AtTip THEN "none" ELSE "X"]
    /\ chain = IF AtTip THEN <<>> ELSE <<"X",43>>
    /\ LET peers == [NewFinalization EXCEPT !.received = "X",
                     !.votes[43] = {"B"}, !.precommits[43] = {"B"}]
       IN IF Joining
          THEN /\ f = IF AtTip THEN NewFinalization ELSE peers
               /\ s = [NewSigner EXCEPT !.phase = "joining", !.stores = "rebuilt",
                       !.step[0] = IF cfg.join = "fenced" THEN 1 ELSE 0]
          \* The full node kept its state at 41. The peers already decided
          \* 42 and 43. There is no local signing key or pending vote.
          ELSE IF FullNodeResume
          THEN /\ f = peers
               /\ s = [NewSigner EXCEPT !.phase = "full", !.stores = "same"]
          \* An older app has 42. FilePV retains a prevote at 44 that
          \* the network has not received. Only the original Comet home
          \* can supply the undecided height's history after replaying 43.
          ELSE /\ f = [peers EXCEPT !.blocks = <<"X">>, !.gate = "confirmed"]
               /\ \E home \in IF Admission THEN {"rebuilt"} ELSE {"same","rebuilt"} :
                    \E cleanup \in IF ~Admission /\ home = "rebuilt" THEN {"none","pending"} ELSE {"none"} :
                        s = [NewSigner EXCEPT !.phase = "checking", !.stores = home,
                             !.cleanup = cleanup, !.launch = IF Admission THEN "observer" ELSE "off",
                             !.step[0] = 1, !.restartStep = 1]
    /\ c = [NewCheckpoint EXCEPT !.matched = Unmatched,
            \* In HaltedJoin the new session sees the same checkpoint at
            \* restart. JoinRefresh can observe the later L1 block in place.
            !.included = CASE HaltedJoin -> [@ EXCEPT !.pin = view.finalized]
                           [] JoinRefresh -> Header(41,JoinEL(41),view.finalized)
                           [] OTHER -> @,
            !.cuts = IF AtTip THEN <<>> ELSE <<ParentCut,ParentCut>>]

\* DATA-5.4-1/2a/4. Walk down from the latest finalized record, never
\* from an included but unfinalized landing. A skipped height needs EL
\* sync, whereas a missing record on the parent path refuses the start.
RECURSIVE Lookup(_)
Lookup(h) ==
    IF h < boot.head THEN "backfill"
    ELSE IF h \notin DOMAIN inbox.records THEN "exit"
    ELSE LET r == inbox.records[h] IN
         IF r.generation # inbox.generation THEN "exit"
         ELSE IF h = boot.head THEN "found" ELSE Lookup(r.parent)
ImportedHeaders ==
    (inbox.start..boot.head) \ (IF cfg.join = "shortHistory" THEN {inbox.start+3} ELSE {})
ImportedState == IF cfg.join = "noState" THEN {} ELSE {boot.head-2}
BaseGeneration == IF cfg.join = "foreignGeneration" THEN 1 ELSE 0
\* SYNC-9-7. An operator may supply a corrected staking snapshot on a
\* later start. The first process refused before installing any state.
RetryableRefusal == cfg.join = "conflict" /\ boot.stage = "exit"
CheckImport ==
    /\ boot.stage \in {"start","waiting","awaitL1"} \/ RetryableRefusal
    /\ LET h == boot.head
           o == inbox.start
           path == IF h = o THEN "genesis" ELSE Lookup(c.final.height)
           fresh == [boot EXCEPT !.session = c.final.pin]
       IN CASE cfg.join = "badGenesis" -> boot' = [boot EXCEPT !.stage = "exit"]
            [] h > c.final.height -> boot' = [boot EXCEPT !.stage = "awaitL1"]
            [] h <= o + 2 /\ h < c.final.height -> boot' = [boot EXCEPT !.stage = "backfill"]
            [] OTHER ->
               IF path \in {"backfill","exit"} THEN boot' = [boot EXCEPT !.stage = path]
               ELSE IF h > o /\ inbox.records[h].leaf.el #
                             (IF cfg.join = "wrongImport" THEN "other" ELSE JoinEL(h))
               THEN boot' = [boot EXCEPT !.stage = "exit"]
               ELSE IF h <= o + 2
               THEN boot' = [fresh EXCEPT !.stage = "genesis", !.prefix = o]
               ELSE IF h-2 \notin ImportedState \/ BaseGeneration # inbox.generation
                       \/ ~((o..h) \subseteq ImportedHeaders)
                       \/ (cfg.join = "conflict" /\ ~RetryableRefusal)
               THEN boot' = [boot EXCEPT !.stage = "exit"]
               ELSE LET r == inbox.records[h] IN
                    boot' = [fresh EXCEPT !.stage = "inspect", !.prefix = h - 2,
                             !.baseHash = JoinEL(h - 2), !.appSet = h, !.published = h,
                             !.root = [height |-> h, pin |-> c.final.pin, domain |-> r.generation,
                                       el |-> r.leaf.el, comet |-> r.leaf.comet]]
\* The durable root survives a commit. Its file is offered again only
\* while the store is still at the imported base.
ResumePublication(root, height) ==
    IF root # 0 /\ height = root - 2 THEN root ELSE 0
Start ==
    /\ boot.stage = "start"
    /\ IF boot.crash # "none"
       \* Resume the durable app. Publish its original root only until
       \* the first commit, even if L1 now has a newer checkpoint.
       THEN IF inbox.generation # s.domain THEN boot' = [boot EXCEPT !.stage = "exit"]
            ELSE LET offered == ResumePublication(boot.root.height, boot.prefix) IN
                 boot' = [boot EXCEPT !.session = c.final.pin, !.published = offered,
                          !.stage = IF offered # 0 THEN "inspect" ELSE "first"]
       ELSE IF cfg.join = "retry" THEN boot' = [boot EXCEPT !.stage = "waiting"]
            ELSE CheckImport
SyncEL ==
    /\ boot.stage = "backfill"
    /\ boot' = [boot EXCEPT !.head = c.final.height, !.stage = "waiting"]
GenesisReplay ==
    /\ boot.stage = "genesis"
    /\ LET tip == IF boot.prefix < boot.head THEN boot.prefix + 1 ELSE boot.prefix IN
       boot' = [boot EXCEPT !.prefix = tip, !.stage = IF tip = boot.head THEN "done" ELSE @,
                !.store = IF tip > InitialStart THEN "genesisBlock" ELSE @,
                !.oldest = IF tip > InitialStart /\ @ = 0 THEN tip ELSE @]

InspectStores ==
    /\ boot.stage = "inspect"
    /\ IF boot.store = "block" THEN boot' = [boot EXCEPT !.stage = "replay"]
       ELSE boot' = [boot EXCEPT !.stage = "rpc", !.store = "empty", !.headers = <<>>]

\* DATA-5.4-3a. Authenticate s and walk back to s-2, then verify s-1
\* forward using its commit. The s-1 header carries the base app hash.
\* Validator sets are labelled by signing height. Age alone cannot
\* exclude the landed tip, even after the default trust period.
GoodHeaders ==
    LET h == boot.head IN
    [available |-> TRUE, domain |-> 0, hash |-> <<"comet",JoinEL(h)>>,
     heights |-> <<h,h-1,h-2>>, linkTip |-> TRUE, linkBase |-> TRUE, commit |-> TRUE,
     app |-> JoinEL(h-2), lastCommit |-> h-2, validators |-> h-1, next |-> h,
     params |-> "genesis"]
Responses ==
    IF cfg.join # "badRPC" THEN {GoodHeaders}
    ELSE {[GoodHeaders EXCEPT !.available = FALSE], [GoodHeaders EXCEPT !.domain = 1],
          [GoodHeaders EXCEPT !.hash = <<"comet","other">>],
          [GoodHeaders EXCEPT !.linkTip = FALSE], [GoodHeaders EXCEPT !.linkBase = FALSE],
          [GoodHeaders EXCEPT !.commit = FALSE], [GoodHeaders EXCEPT !.app = boot.root.el],
          [GoodHeaders EXCEPT !.params = "other"]}
VerifyOffline ==
    /\ boot.stage = "rpc"
    /\ \E h \in Responses :
         LET ok == /\ h.available /\ h.domain = boot.root.domain /\ h.hash = boot.root.comet
                   /\ h.heights = <<boot.root.height,boot.prefix+1,boot.prefix>>
                   /\ h.heights[1] <= Decided
                   /\ h.linkTip /\ h.linkBase /\ h.commit /\ h.app = boot.baseHash
         IN boot' = [boot EXCEPT !.headers = <<h>>, !.stage = IF ok THEN "write" ELSE "failed"]

\* Stock builds both databases in a staging directory. The launcher
\* checks consensus parameters before installing state.db, then
\* blockstore.db. A crash between renames leaves no usable block.
SaveStore ==
    /\ boot.stage = "write"
    /\ IF boot.store = "staged" /\ boot.headers[1].params # "genesis"
       THEN boot' = [boot EXCEPT !.stage = "failed"]
       ELSE LET next == CASE boot.store = "empty" -> "state"
                          [] boot.store = "state" -> "commit"
                          [] boot.store = "commit" -> "staged"
                          [] boot.store = "staged" -> "installedState"
                          [] boot.store = "installedState" -> "ready"
                          [] boot.store = "ready" -> "running"
                          [] boot.store = "running" -> "block"
            IN boot' = [boot EXCEPT !.store = next, !.stage = IF next = "block" THEN "replay" ELSE @,
                        !.oldest = IF next = "block" THEN boot.prefix + 1 ELSE @]
Interrupt ==
    /\ cfg.join \in {"capable","fenced","tip"} /\ boot.crash = "none"
    /\ boot.store # "empty"
    /\ boot.stage \in {"write","replay"} \/ (AtTip /\ boot.stage = "first")
    /\ boot' = [boot EXCEPT !.crash = IF boot.stage = "first" THEN "first" ELSE boot.store,
                !.stage = "start", !.published = 0]
FirstBlock ==
    /\ boot.stage = "replay"
    /\ LET h == boot.headers[1] IN
       boot' = [boot EXCEPT !.stage = "first", !.prefix = @ + 1,
                !.first = <<h.lastCommit,h.validators,h.next>>]
SecondBlock ==
    /\ boot.stage = "first"
    /\ boot' = [boot EXCEPT !.stage = "landed", !.prefix = @ + 1]
CatchUp ==
    /\ boot.stage = "landed"
    \* An older import must expose each commit up to the target.
    \* A node already at 41 only finishes replay.
    /\ IF boot.prefix < 40
       THEN boot' = [boot EXCEPT !.prefix = @ + 1]
       ELSE boot' = [boot EXCEPT !.stage = "done", !.prefix = 41,
                     !.author = IF cfg.join = "legacyRPC" THEN "other" ELSE "replay"]

BootWork ==
    /\ s.phase = "joining"
    /\ Start \/ InspectStores \/ SaveStore \/ FirstBlock \/ SecondBlock \/ CatchUp \/ GenesisReplay
RetryImport == (boot.stage \in {"waiting","awaitL1"} \/ RetryableRefusal) /\ CheckImport
BootInput ==
    /\ s.phase = "joining"
    /\ VerifyOffline \/ Interrupt \/ SyncEL \/ RetryImport
BootStopped == boot.stage \in {"exit","failed","awaitL1"}

FinishJoin ==
    /\ s.phase = "joining" /\ boot.stage = "done" /\ Applied >= JoinEnd
    /\ s' = [s EXCEPT !.phase = IF FullJoin THEN "full" ELSE "checking"]

\* An unavailable or lagging source preserves the entire last result.
\* Only a previously ready process backs off. Time can pass without a poll.
MissFinality ==
    /\ ~boot.paused /\ boot' = [boot EXCEPT !.paused = WorkerReady] /\ UNCHANGED c
RetryTime ==
    /\ boot.paused /\ boot' = [boot EXCEPT !.paused = FALSE] /\ UNCHANGED c

\* SYNC-9-6a. The imported root bounds the first observed L2 height.
\* Once a poll has authenticated its own L1 block, later polls cannot
\* go back behind that block. A later proof of the same checkpoint
\* preserves an earlier record. The external L1 never moves backwards.
PollWith(cut, available) ==
    /\ ~boot.paused
    /\ IF cut.pin < boot.observed.pin \/ cut.height < boot.root.height
       THEN MissFinality
       ELSE LET cached == SameLanding(boot.observed,cut) /\ boot.record # EmptyRecord
                reply == IF cached THEN boot.record ELSE IF available THEN Slot257(cut) ELSE EmptyRecord
            IN /\ boot' = [boot EXCEPT !.observed = cut, !.record = reply]
               /\ IF reply = EmptyRecord \/ Applied < cut.height \/ SameLanding(c.matched,cut)
                  THEN UNCHANGED c
                  ELSE CompareRecord(IF cached THEN RecordSource ELSE cut,reply)
PollAt(cut) == \E available \in BOOLEAN : PollWith(cut,available)
PollTarget == PollAt(c.final)
PollEarlier == c.final = c.included /\ PollAt(ParentCut)
PollOrigin ==
    /\ boot.observed = Unmatched /\ cfg.base = 39 /\ c.final = c.included
    /\ PollAt(Header(InitialStart,"genesis",ParentCut.pin - 1))
JoinPoll ==
    /\ JoinRefresh /\ boot.root # EmptyRoot /\ ~c.revoked
    /\ PollTarget \/ PollEarlier \/ PollOrigin \/ MissFinality \/ RetryTime
\* SYNC-9-4. The opening height distinguishes the initial session from a
\* resumed one. Toggle one bit on every clean restart, even at the same
\* height with the same L1 pin, so the event cannot collapse into stutter.
\* The original root still belongs to the imported app. Only a resume
\* at the base re-offers the file, which then lasts for that session.
ResumeJoin ==
    /\ JoinRefresh /\ boot.store = "block"
    /\ boot.stage \in {"replay","first","landed","done"}
    /\ boot' = [boot EXCEPT !.oddResume = ~@, !.resumeAt = Applied, !.session = c.final.pin,
                !.published = ResumePublication(boot.root.height, Applied),
                !.observed = Unmatched, !.record = EmptyRecord, !.paused = FALSE]
    /\ c' = [c EXCEPT !.matched = Unmatched]

\* Start a fresh session at the same tip. The saved root and both
\* stores survive. Neither the bootstrap file nor session trust does.
ReopenTip ==
    /\ HaltedJoin /\ s.phase = "full" /\ Trusted /\ boot.stage = "done"
    /\ boot' = [boot EXCEPT !.stage = "reopened", !.session = c.included.pin,
                !.published = ResumePublication(boot.root.height, Applied)]
    /\ c' = [c EXCEPT !.matched = Unmatched, !.waitedForRecord = FALSE, !.final = c.included]
NoticeRecovery ==
    /\ s.phase = "joining" /\ Applied < 41 /\ ~BootStopped
    /\ inbox.generation > s.domain
    /\ s' = [s EXCEPT !.source = "poll", !.phase = "halted"]

BootSafety ==
    IF FullNodeResume THEN
         /\ boot = NewBoot /\ s.phase = "full" /\ s.stores = "same"
         /\ Decided = 43 /\ Applied \in 41..43
         /\ ~CanSign(Applied + 1) /\ Saved = 0 /\ s.launch = "off"
         /\ f.votes[44] = {} /\ f.precommits[44] = {}
    ELSE IF ~Joining THEN boot = NewBoot
    ELSE /\ boot.prefix = 0 \/ boot.prefix \in InitialStart..41
         \* Seen commits at the offline base do not populate the block store.
         /\ boot.oldest = CASE boot.store = "genesisBlock" -> InitialStart + 1
                            [] boot.store = "block" -> boot.root.height - 1
                            [] OTHER -> 0
         /\ boot.store = "genesisBlock" =>
              boot.root = EmptyRoot /\ boot.prefix > InitialStart /\ boot.headers = <<>>
         /\ AtTip => Decided = 41 /\ f.blocks = <<>>
         /\ FullJoin =>
              /\ s.phase \in {"joining","full"} /\ s.launch = "off" /\ Saved = 0
              /\ ~CanSign(Applied + 1) /\ (c.final.height = 41 \/ (JoinRefresh /\ c.final = ParentCut))
              /\ s.phase = "full" =>
                   /\ Applied = Decided
                   /\ boot.root.height = CASE cfg.join \in {"one","two"} -> 0
                                          [] cfg.join = "linked" -> ImportHeight
                                          [] OTHER -> Decided
              /\ cfg.join = "linked" => boot.head = ImportHeight /\ boot.stage # "backfill"
         /\ boot.oddResume \in BOOLEAN
         /\ boot.resumeAt = 0 => ~boot.oddResume
         /\ boot.resumeAt # 0 =>
              /\ JoinRefresh /\ boot.store = "block"
              /\ boot.resumeAt \in (boot.root.height - 2)..Applied
              /\ (boot.published # 0) <=> (boot.resumeAt = boot.root.height - 2)
         /\ JoinRefresh =>
              /\ c.included = Header(41,JoinEL(41),view.finalized)
              /\ boot.paused => WorkerReady
              /\ boot.root # EmptyRoot => SessionTarget.pin = boot.session /\ boot.session > 0
              /\ Trusted => Applied >= SessionTarget.height
              /\ boot.observed \in {Unmatched,ParentCut,c.included}
              /\ c.matched.height <= boot.observed.height /\ boot.observed.height <= c.final.height
              /\ boot.observed # Unmatched =>
                   /\ boot.root # EmptyRoot /\ boot.observed.height >= boot.root.height
                   /\ boot.observed.pin \in ParentCut.pin..c.final.pin
              /\ boot.record # EmptyRecord =>
                   /\ boot.observed # Unmatched /\ SameLanding(RecordSource,boot.observed)
                   /\ boot.record.pin \in ParentCut.pin..boot.observed.pin
                   /\ boot.record = Slot257(RecordSource)
              /\ WorkerReady =>
                   /\ Applied >= boot.observed.height /\ boot.stage \in {"landed","done"}
                   /\ boot.record # EmptyRecord /\ c.matched = RecordSource
                   /\ boot.record.el = BlockAt(f.blocks,boot.observed.height)
                   /\ boot.record.comet = <<"comet",boot.record.el>>
         /\ ~JoinRefresh => boot.observed = Unmatched /\ boot.record = EmptyRecord /\ ~boot.paused
         /\ boot.stage = "reopened" =>
              /\ HaltedJoin /\ s.phase = "full" /\ boot.published = 0
              /\ boot.root.pin < boot.session /\ boot.session = c.final.pin
              /\ Trusted => c.matched.pin = boot.session
         \* A poll can still be pending after the L1 block finalizes.
         /\ boot.stage = "awaitL1" =>
              /\ cfg.join = "ahead" /\ boot.head = ImportHeight /\ boot.head >= c.final.height
              /\ boot.prefix = 0 /\ boot.root = EmptyRoot /\ boot.published = 0
              /\ boot.store = "empty" /\ ~Trusted
         /\ cfg.join = "ahead" /\ c.final.height < ImportHeight =>
              boot.stage \in {"start","awaitL1"}
         /\ boot.stage = "backfill" => boot.head < c.final.height /\ boot.prefix = 0
         /\ RetryableRefusal =>
              /\ boot.prefix = 0 /\ boot.published = 0 /\ boot.root = EmptyRoot
              /\ boot.store = "empty" /\ ~c.revoked /\ ~Trusted /\ ~CanSign(42)
         /\ cfg.join \in {"shallow","between","empty"} /\ boot.head = ImportHeight =>
              boot.stage \in {"start","backfill"}
         /\ boot.root.height # 0 =>
              /\ boot.head = IF AtTip /\ cfg.join # "linked" THEN 41 ELSE 39
              /\ boot.head > InitialStart + 2 /\ boot.root.height = boot.head
              /\ boot.root.domain = 0 /\ boot.root.pin <= boot.session /\ boot.session <= c.final.pin
              /\ boot.root.el = JoinEL(boot.head) /\ boot.root.comet = <<"comet",boot.root.el>>
              /\ boot.appSet = boot.head /\ boot.baseHash = JoinEL(boot.head - 2)
              /\ boot.prefix >= boot.head - 2
              /\ boot.stage \in {"inspect","rpc","write","replay","failed"} =>
                   boot.prefix = boot.head - 2 /\ boot.published = boot.head
              /\ boot.stage = "first" => boot.prefix = boot.head - 1
              /\ boot.stage = "landed" =>
                   boot.prefix = boot.head \/ (boot.head = 39 /\ boot.prefix = 40)
              /\ boot.prefix >= boot.head - 1 =>
                   /\ boot.first = <<boot.head-2,boot.head-1,boot.appSet>>
                   /\ boot.published = IF boot.crash = "first" \/ boot.stage = "reopened"
                                          \/ boot.resumeAt >= boot.head - 1
                                       THEN 0 ELSE boot.head
         /\ boot.stage \in {"inspect","rpc","write","replay","first","landed","failed"} =>
              /\ boot.root.height # 0
              /\ cfg.join \notin {"wrongImport","shortHistory","badGenesis","noState",
                                  "foreignGeneration","unretained"}
         /\ boot.stage = "write" =>
              boot.headers = <<GoodHeaders>> \/
                 (boot.headers = <<[GoodHeaders EXCEPT !.params = "other"]>> /\
                  boot.store \in {"empty","state","commit","staged"})
         /\ boot.store \in {"installedState","ready","running","block"} =>
              boot.headers = <<GoodHeaders>>
         /\ boot.stage = "failed" =>
              /\ boot.headers # <<>> /\ boot.headers # <<GoodHeaders>>
              /\ boot.store = IF boot.headers[1].params = "other" THEN "staged" ELSE "empty"
         /\ boot.stage = "rpc" => boot.store = "empty" /\ boot.headers = <<>>
         /\ boot.stage \in {"replay","first","landed"} => boot.store = "block"
         /\ boot.stage = "genesis" \/ (boot.stage \in {"done","reopened"} /\ boot.root = EmptyRoot) =>
              /\ cfg.join \in {"origin","one","two"} /\ boot.published = 0
              /\ boot.store = IF boot.prefix = InitialStart THEN "empty" ELSE "genesisBlock"
              /\ boot.headers = <<>>
         /\ boot.stage \in {"done","reopened"} =>
              /\ boot.prefix = 41
              /\ boot.root # EmptyRoot =>
                   /\ boot.store = "block" /\ boot.headers = <<GoodHeaders>>
                   /\ boot.author = IF cfg.join = "legacyRPC" THEN "other" ELSE "replay"
         /\ cfg.join = "fenced" =>
              /\ s.stores = "rebuilt" /\ Saved = 1 /\ "A" \notin f.votes[44] /\ ~Nil44
              /\ s.phase = "live" => Applied >= 44
         /\ ((Trusted /\ ~JoinRefresh) \/ s.phase = "live" \/ "A" \in f.votes[44] \/ Nil44) =>
              /\ Applied >= JoinEnd /\ boot.stage \in {"done","reopened"} /\ inbox.generation = 0
         /\ CanSign(Applied + 1) => s.phase = "live" /\ ~c.revoked

PollOrder ==
    /\ boot.observed # boot'.observed =>
         /\ JoinRefresh /\ boot'.observed \in {ParentCut,c.final}
         /\ boot.observed.pin < boot'.observed.pin
         /\ boot.observed.height < boot'.observed.height \/ SameLanding(boot.observed,boot'.observed)
    /\ boot.record # boot'.record =>
         /\ JoinRefresh
         /\ boot.record # EmptyRecord => boot.observed.height < boot'.observed.height
         /\ boot'.record # EmptyRecord => boot'.record.pin = boot'.observed.pin
    /\ JoinRefresh =>
         /\ boot.observed # boot'.observed \/ boot.record # boot'.record =>
              (WorkerReady' <=> (boot'.record # EmptyRecord /\ Applied >= boot'.observed.height))
         /\ boot.root # EmptyRoot => UNCHANGED <<boot.session,boot.published>>
         /\ Applied' > Applied =>
              UNCHANGED <<boot.observed,boot.record,boot.paused,c.matched,WorkerReady>>
         /\ c'.final # c.final => UNCHANGED <<boot,c.matched,WorkerReady>>
         /\ boot.paused => UNCHANGED <<boot.observed,boot.record,c.matched,WorkerReady>>
         /\ ~boot.paused /\ boot'.paused => WorkerReady /\ UNCHANGED <<boot.observed,boot.record,c>>
         /\ c.matched # c'.matched =>
              /\ boot'.observed \in {ParentCut,c.final} /\ boot'.record # EmptyRecord
              /\ WorkerReady' /\ UNCHANGED Applied
    /\ boot # boot' =>
         IF boot'.stage = "reopened"
         THEN /\ boot.stage = "done" /\ Trusted /\ ~Trusted' /\ c'.matched = Unmatched
              /\ UNCHANGED <<boot.prefix,boot.store,boot.headers,c.included>>
              /\ boot'.session > boot.session /\ c'.final.pin = boot'.session
         ELSE IF JoinRefresh /\ c'.matched # c.matched
              THEN c' = [c EXCEPT !.matched = RecordSource']
              ELSE UNCHANGED c

BootOrder ==
    /\ IF boot'.oddResume # boot.oddResume
       THEN /\ JoinRefresh /\ boot.store = "block"
            /\ boot'.resumeAt = Applied
            /\ boot'.session = c.final.pin /\ ~WorkerReady' /\ ~Trusted'
            /\ boot'.observed = Unmatched /\ boot'.record = EmptyRecord /\ ~boot'.paused
            /\ UNCHANGED <<boot.stage,boot.prefix,boot.first,boot.appSet,boot.author,
                           boot.store,boot.headers,boot.oldest,boot.crash>>
            /\ c' = [c EXCEPT !.matched = Unmatched]
       ELSE UNCHANGED boot.resumeAt /\ PollOrder
    /\ boot # boot' => UNCHANGED <<s, f, chain, inbox>>
    /\ boot'.stage = "inspect" /\ boot.stage # "inspect" =>
         /\ boot.stage \in {"start","waiting","awaitL1","exit"} /\ inbox.generation = 0
         /\ boot.stage = "awaitL1" => c.final.height >= boot.head
         /\ (boot.stage = "exit") <=> (cfg.join = "conflict")
         /\ cfg.join = "retry" => boot.stage = "waiting"
         /\ boot'.session = c.final.pin /\ boot'.root.height = boot.head
         /\ UNCHANGED boot.store
    /\ boot.root # EmptyRoot => UNCHANGED <<boot.root,boot.baseHash,boot.head>>
    /\ boot.stage = "inspect" /\ boot.stage # boot'.stage =>
         IF boot.store = "block"
         THEN boot'.stage = "replay" /\ UNCHANGED <<boot.store,boot.headers>>
         ELSE boot'.stage = "rpc" /\ boot'.store = "empty" /\ boot'.headers = <<>>
    /\ boot'.crash # boot.crash =>
         /\ boot'.stage = "start" /\ boot'.published = 0
         /\ boot'.crash = IF boot.stage = "first" THEN "first" ELSE boot.store
         /\ UNCHANGED <<boot.store,boot.prefix,boot.headers>>
    /\ boot.store \in {"block","genesisBlock"} => UNCHANGED <<boot.store,boot.oldest>>
    /\ boot.oldest # boot'.oldest =>
         /\ boot.oldest = 0 /\ boot'.oldest = boot.prefix + 1
         /\ boot.stage = "genesis" \/ (boot.stage = "write" /\ boot.store = "running")
    /\ boot.stage = "write" /\ boot'.store # boot.store =>
         <<boot.store,boot'.store>> \in {<<"empty","state">>,<<"state","commit">>,
                                        <<"commit","staged">>,<<"staged","installedState">>,
                                        <<"installedState","ready">>,<<"ready","running">>,<<"running","block">>}
    /\ boot'.prefix # boot.prefix =>
         CASE boot.prefix = 0 ->
                IF boot'.stage = "genesis" THEN boot'.prefix = InitialStart
                ELSE boot'.prefix = boot.head - 2 /\ boot'.stage = "inspect"
           [] boot.stage = "genesis" -> boot'.prefix = boot.prefix + 1
           [] boot.stage = "replay" -> boot'.stage = "first" /\ boot'.prefix = boot.prefix + 1
           [] boot.stage = "first" -> boot'.stage = "landed" /\ boot'.prefix = boot.prefix + 1
           [] OTHER -> boot.stage = "landed" /\ boot'.prefix = boot.prefix + 1
    /\ Joining /\ s'.phase = "live" /\ s.phase # "live" =>
         /\ s.phase = "checking" /\ c.matched = c.final /\ inbox.generation = s.domain
         /\ Applied >= JoinEnd /\ (Saved > 0 => Applied >= 44)
    /\ Joining /\ SignedByA =>
         /\ Applied = 43 /\ s.phase = "live" /\ inbox.generation = 0
BootProgress ==
    /\ boot.stage = "start" ~> (boot.stage # "start" \/ s.phase = "halted")
    /\ boot.stage = "inspect" ~> (boot.stage # "inspect" \/ s.phase = "halted")
    /\ boot.stage = "genesis" ~> (boot.stage = "done")
    /\ (boot.stage \in {"write","replay","first","landed"} /\ boot.headers = <<GoodHeaders>>)
         ~> (Applied >= JoinEnd \/ boot.stage = "start" \/ s.phase = "halted")
    /\ (boot.stage = "write" /\ boot.headers # <<GoodHeaders>>)
         ~> (boot.stage = "failed" \/ s.phase = "halted")
    /\ (s.phase = "joining" /\ Applied >= JoinEnd)
         ~> (s.phase = IF FullJoin THEN "full" ELSE "checking")
    /\ (Joining /\ s.phase = "checking" /\ Trusted /\ cfg.join # "fenced")
         ~> (s.phase = "live" \/ ~Trusted)

NoResumeLag == ~(Applied = 41 /\ c.final.height = 43 /\ ~Trusted)
NoResumeFirst == ~(Applied = 42 /\ c.final.height = 43 /\ ~Trusted)
NoResumeAwaitRecord == ~(Applied = 43 /\ c.final.height = 43 /\ ~Trusted)
NoResumeLatest == ~(Applied = 43 /\ Trusted /\ c.matched.height = 43 /\ c.lagged)
NoResumeRefresh == ~(c.matched.height = 40 /\ c.final.height = 43 /\ ~Trusted)
NoResumeAfterReadMiss == ~(Applied = 43 /\ c.waitedForRecord /\ Trusted /\ c.matched.height = 43)

NoPausedMatch == ~(boot.paused /\ Applied = 39 /\ c.matched.height = 39 /\ c.final.height = 41 /\ Trusted)
NoPausedAtTip == ~(boot.paused /\ Applied = 41 /\ c.matched.height = 39 /\ c.final.height = 41)
NoParentReady == ~(Applied = 39 /\ Trusted /\ c.final = ParentCut)
NoLaterFinality == ~(c.final.height = 41 /\ Trusted /\ boot.observed = ParentCut /\ cfg.base = 39)
NoNewTargetWait == ~(Applied = 39 /\ c.matched = ParentCut /\ boot.observed.height = 41
                     /\ boot.record = EmptyRecord /\ ~Trusted)
NoNewRecordWait == ~(Applied = 40 /\ c.matched = ParentCut /\ boot.observed.height = 41
                     /\ boot.record # EmptyRecord /\ ~Trusted)
NoLateRecord == ~(Applied = 41 /\ c.matched = ParentCut /\ boot.observed.height = 41
                  /\ boot.record = EmptyRecord /\ ~Trusted)
NoNewTargetReady == ~(Trusted /\ c.matched.height = 41 /\ boot.session < c.matched.pin /\ cfg.base = 39)
NoLaterObservation == ~(c.final.pin = 101 /\ boot.observed.pin = 100 /\ Trusted /\ cfg.base = 41)
NoEarlierRecord == ~(boot.observed.pin = 101 /\ boot.record.pin = 100 /\ Applied = 40 /\ ~Trusted)
NoEarlierMatch == ~(boot.observed.pin = 101 /\ c.matched.pin = 100 /\ Trusted)
NoLaterRecord == ~(boot.session = 100 /\ boot.observed.pin = 101 /\ boot.record.pin = 101
                   /\ cfg.base = 41 /\ Trusted)
NoFirstEarlierRead == ~(boot.session = 101 /\ boot.observed = ParentCut /\ cfg.base = 39
                        /\ boot.record # EmptyRecord /\ Applied = 37 /\ ~Trusted)
\* These reachability checks flag the gap even if replay is already complete.
ReadyBelowStart == WorkerReady /\ ~Trusted /\ c.matched.height < SessionTarget.height
NoFirstEarlierMatch == ~(boot.session = 101 /\ boot.observed = ParentCut /\ cfg.base = 39
                         /\ Applied = 39 /\ ReadyBelowStart)
NoEarlierAtTip == ~(boot.session = 101 /\ c.matched = ParentCut /\ Applied = 41 /\ ReadyBelowStart)
NoEarlierBelowTip == ~(boot.session = 101 /\ cfg.base = 39 /\ c.matched = ParentCut
                       /\ boot.observed = c.included /\ Applied = 41 /\ ~Trusted)

NoEvenAtBase == ~(boot.resumeAt # 0 /\ ~boot.oddResume /\ Applied = 37 /\ boot.published = 39 /\ boot.observed = Unmatched)
NoEvenMatched == ~(boot.resumeAt # 0 /\ ~boot.oddResume /\ boot.root.pin = 100 /\ boot.session = 101
                   /\ boot.published = 0 /\ Applied = 41 /\ Trusted /\ c.matched = c.included)
NoBaseResume == ~(boot.resumeAt = 37 /\ Applied = 41 /\ boot.published = 39 /\ Trusted)
NoFirstResume == ~(boot.resumeAt = 38 /\ Applied = 38 /\ boot.published = 0 /\ boot.observed = Unmatched)
NoRootResume == ~(boot.resumeAt = 39 /\ Applied = 39 /\ c.matched = ParentCut /\ Trusted)
NoLaterResume == ~(boot.resumeAt = 40 /\ boot.root.pin = 100 /\ boot.session = 101
                   /\ c.matched = c.included /\ Trusted /\ cfg.base = 39)
NoReadyResume == ~(boot.resumeAt = 41 /\ boot.root.pin = 100 /\ boot.session = 101
                   /\ boot.record.pin = 101 /\ Trusted /\ cfg.base = 41)

NoTipBackfill == ~(cfg.join = "empty" /\ boot.stage = "backfill")
NoTipShallow == ~(cfg.join = "shallow" /\ boot.stage = "backfill" /\ ImportHeight = InitialStart + 2)
NoTipGenesis == ~(cfg.join = "two" /\ boot.stage = "reopened" /\ Trusted /\ boot.root = EmptyRoot
                  /\ boot.store = "genesisBlock" /\ boot.oldest = InitialStart + 1)
NoTipAncestor == ~(cfg.join = "linked" /\ boot.stage = "landed" /\ Applied = 39 /\ ~Trusted)
NoTipPenultimate == ~(cfg.join = "linked" /\ boot.stage = "landed" /\ Applied = 40 /\ ~Trusted)
NoTipBeforeMatch == ~(cfg.join = "linked" /\ s.phase = "full" /\ boot.stage = "done"
                      /\ Applied = Decided /\ c.matched = Unmatched /\ ~Trusted)
NoTipRetained == ~(boot.stage = "reopened" /\ Trusted /\ boot.root.height = 39
                   /\ c.matched.height = 41 /\ c.matched.pin > boot.root.pin)
NoTipFirst == ~(cfg.join = "empty" /\ boot.stage = "first" /\ Applied = 40 /\ Decided = 41 /\ ~Trusted)
NoTipFresh == ~(cfg.join = "empty" /\ boot.stage = "done" /\ Trusted /\ boot.published = 41)
NoTipUnmatched == ~(boot.stage = "reopened" /\ ~Trusted /\ c.matched = Unmatched)
NoTipMissingRecord == ~(boot.stage = "reopened" /\ c.waitedForRecord /\ ~Trusted)
NoTipRechecked == ~(boot.stage = "reopened" /\ Trusted /\ boot.root.height = 41
                    /\ c.matched.pin > boot.root.pin)

NoHaltedTip == ~(cfg.join = "tip" /\ Decided = 41 /\ Trusted /\ boot.crash = "none")
NoPostCommitRestart == ~(boot.crash = "first" /\ boot.published = 0 /\ Trusted)
NoAtOrigin == ~(cfg.join = "origin" /\ Trusted /\ Applied = 41 /\ boot.root = EmptyRoot)
NoBadOrigin == ~(cfg.fault = "originComet" /\ c.revoked /\ s.phase = "checking")
NoFirstOffset == ~(cfg.join = "one" /\ boot.stage = "genesis" /\ Applied = 40)
NoSecondOffset == ~(cfg.join = "two" /\ boot.stage = "genesis" /\ Applied = 39)
NoThirdOffset == ~(cfg.join = "three" /\ boot.root.height = 41 /\ Applied = 39 /\ boot.stage = "rpc")
NoShallowSync == ~(cfg.join = "shallow" /\ boot.head = 41 /\ Trusted)
NoSkippedImport == ~(cfg.join = "between" /\ boot.stage = "backfill")
NoAheadOfL1 == ~(cfg.join = "ahead" /\ boot.stage = "awaitL1" /\ boot.prefix = 0)
NoAheadIncluded == ~(boot.stage = "awaitL1" /\ c.included.height = 41 /\ c.final.height = 40)
NoAheadRepoll == ~(boot.stage = "awaitL1" /\ c.final.height = 41 /\ ENABLED RetryImport)
NoAheadReady == ~(cfg.join = "ahead" /\ Trusted /\ boot.root.height = 41)
NoMissingBaseState == ~(cfg.join = "noState" /\ boot.stage = "exit")
NoBadCommit == ~(boot.stage = "failed" /\ ~boot.headers[1].commit)
NoConsumedRetry == ~(boot.crash = "running" /\ boot.stage = "rpc" /\ boot.store = "empty")

NoOlderApp == ~(Applied = 42 /\ Trusted /\ Saved = 1 /\ ~CanSign(43))
NoHomeReplay == ~(Applied = 43 /\ s.stores = "same" /\ CanSign(44))
NoRestoredWait == ~(Applied = 43 /\ s.stores = "rebuilt" /\ Trusted /\ ~CanSign(44))
NoRestoredResume == ~(Applied = 44 /\ s.stores = "rebuilt" /\ CanSign(45))
NoRestoredPending == ~(Applied = 44 /\ ~Trusted /\ Saved = 1 /\ ~CanSign(45))
NoUntrustedCleanup == ~(Applied = 42 /\ s.cleanup = "cleared" /\ ~Trusted)
NoLateRestoreTrust == ~(Applied = 43 /\ s.cleanup = "cleared" /\ ~Trusted)

NoAlignedVote == ~(cfg.join = "fixedRPC" /\ cfg.b44 = 2 /\ Applied = 44)
NoTrustedNil == ~(Trusted /\ RoundShort /\ c.matched.height = 43)
NoNilWait == ~(Decided = 43 /\ f.author = "rejected" /\ ~Matched /\ s.phase = "live" /\ Saved = 0)
NoMinorityNil == ~(Nil44 /\ cfg.b44 = 3 /\ Applied = 44 /\ f.precommits[44] = {"B"})

NoEarlyRoot == ~(boot.stage = "rpc" /\ boot.root.height = 39 /\ Frontier = 42 /\ c.final.height = 41)
NoReadRetry == ~(cfg.join = "retry" /\ Applied = 44)
NoImportExit == ~(cfg.join = "wrongImport" /\ boot.stage = "exit")
NoShortHistory == ~(cfg.join = "shortHistory" /\ boot.stage = "exit")
NoBadGenesis == ~(cfg.join = "badGenesis" /\ boot.stage = "exit")
NoForeignImport == ~(cfg.join = "foreignGeneration" /\ boot.stage = "exit")
NoMissingRecord == ~(cfg.join = "unretained" /\ boot.stage = "exit")
NoSourceRefusal == ~RetryableRefusal
NoCorrectedStart == ~(cfg.join = "conflict" /\ boot.stage = "inspect" /\ boot.published = 41)
NoMissingRPC == ~(boot.stage = "failed" /\ ~boot.headers[1].available)
NoForeignChain == ~(boot.stage = "failed" /\ boot.headers[1].domain # 0)
NoWrongRoot == ~(boot.stage = "failed" /\ boot.headers[1].hash # boot.root.comet)
NoBadFirstLink == ~(boot.stage = "failed" /\ ~boot.headers[1].linkTip)
NoBadSecondLink == ~(boot.stage = "failed" /\ ~boot.headers[1].linkBase)
NoBadAppHash == ~(boot.stage = "failed" /\ boot.headers[1].app # boot.baseHash)
NoParamReject == ~(boot.stage = "failed" /\ boot.store = "staged" /\ boot.headers[1].params = "other")
NoHalfInstall == ~(boot.crash = "installedState" /\ boot.stage = "rpc" /\ boot.store = "empty")
NoRebootstrap == ~(boot.crash = "state" /\ boot.session > boot.root.pin
                   /\ boot.stage = "write")
NoCommitRetry == ~(boot.crash = "commit" /\ boot.stage = "rpc" /\ boot.store = "empty")
NoReadyRetry == ~(boot.crash = "ready" /\ boot.stage = "rpc" /\ boot.store = "empty")
NoBlockReplay == ~(boot.crash = "block" /\ boot.session > boot.root.pin
                   /\ boot.stage = "replay")
NoCatchUpFence == ~(cfg.join = "fenced" /\ boot.crash = "state" /\ Applied = 43 /\ Trusted)
NoFenceLift == ~(cfg.join = "fenced" /\ boot.crash = "block" /\ Applied = 44 /\ s.phase = "live")
NoSupersededImport == ~(boot.stage = "exit" /\ boot.crash = "ready" /\ inbox.generation = 1)
NoSyncRecovery == ~(s.phase = "halted" /\ boot.prefix = 37)
NoLateGeneration == ~(boot.stage = "done" /\ s.source = "session" /\ Applied = 43)
NoPendingAdmission == ~(s.phase = "checking" /\ c.matched.height = 42 /\ c.final.height = 43
                        /\ ~Trusted /\ ~CanSign(44) /\ Saved = 0)
NoMovingTarget == ~(c.matched.height = 42 /\ c.final.height = 43 /\ ~Trusted
                    /\ "A" \in f.votes[44] /\ ENABLED Precommit("A"))
NoJoinedConflict == ~(s.phase = "live" /\ c.revoked /\ c.matched.height = 41
                      /\ "A" \in f.votes[44] /\ f.precommits[44] = {} /\ ~CanSign(44))
NoJoinVote == ~(boot.root.height = 39 /\ c.matched.height = 43 /\ Applied = 44 /\ "A" \in f.votes[44])
============================================================================
