---------------------------- MODULE CutoverTrace ----------------------------
EXTENDS RecoveryRules, SignHistory, RosterPower, FiniteSets, TLC, TraceData, ShutdownSample
VARIABLES cancel, retry, r, history

\* An active validator has an unsettled suffix. Distinguish it from the
\* recovered first block and its successor even if the old node ran ahead.
Cut == 1
OldTip == 4
First == Cut + 1
Successor == First + 1
Team == Keys(Roster(6))
Online == Team \ {4}
Local == 1
Quorum(votes) == Enough(6, Cardinality(votes))
Bit(x) == IF x THEN 1 ELSE 0

\* Published refers only to the old app's transient startup document.
\* oldFatal denotes the persisted G0 -> G1 halt on that same app store.
\* A retry withdraws the startup document, then refuses on the saved halt.
\* oldKept abstracts the same owner and a nondecreasing FilePV position
\* since the preceding sample, starting before the CLI relaunch. The old
\* signer may be at a pending round beyond the committed head. After exit
\* the fixture additionally requires byte-for-byte preservation.
\* At the last step local samples the retained first state and comet the
\* successor that authenticates its commit.
Emit(event) ==
    \E result \in DisconnectResults(event = 3) :
      history' = Append(history, <<cancel, retry, event, r'.generation, r'.nonce,
                r'.start, Cut, Bit(r'.published), r'.domain, r'.local, r'.comet,
                Bit(r'.ready), Bit(r'.key), r'.vote, Cardinality(r'.votes),
                result[1], result[2],
                Bit(r'.oldKept), Bit(r'.oldFatal)>>)

TraceInit ==
    /\ cancel \in 0..1 /\ retry \in 0..1
    /\ Exporting => cancel = retry
    /\ r = [stage |-> "active", generation |-> 0, nonce |-> 0, start |-> 0,
            domain |-> 0, local |-> OldTip, comet |-> OldTip, published |-> TRUE,
            key |-> TRUE, ready |-> TRUE, verified |-> FALSE,
            oldKept |-> TRUE, oldFatal |-> FALSE, newFile |-> 0,
            vote |-> 0, votes |-> {}]
    /\ history = <<>>

Poll ==
    /\ r.stage = "active"
    /\ r' = [r EXCEPT !.stage = IF cancel = 1 THEN "cancel" ELSE "authorized"]
    /\ Emit(1)
Invalidate ==
    /\ r.stage = "cancel"
    /\ r' = [CancelNonce(r) EXCEPT !.stage = "authorized"]
    /\ Emit(2)
Recover ==
    /\ r.stage = "authorized"
    /\ RecoveryResult(Cut, Cut, r.nonce, cancel, FALSE) = "recovered"
    /\ r' = [AdvanceGeneration(r, Cut) EXCEPT !.stage = "changed"]
    /\ UNCHANGED history
Retire ==
    /\ r.stage = "changed" /\ r.generation > r.domain
    /\ r' = [r EXCEPT !.stage = IF retry = 1 THEN "retry" ELSE "retired",
             !.key = FALSE, !.ready = FALSE, !.comet = 0, !.oldFatal = TRUE]
    /\ Emit(3)
RefuseOldStore ==
    /\ r.stage = "retry" /\ r.oldFatal
    /\ r' = [r EXCEPT !.stage = "retired", !.published = FALSE]
    /\ Emit(4)
Install ==
    /\ r.stage = "retired" /\ ~r.key
    /\ r' = [r EXCEPT !.stage = "installed", !.domain = r.generation, !.local = 0]
    /\ Emit(5)
VerifyStart ==
    /\ r.stage = "installed" /\ r.start = Cut /\ r.generation = r.domain
    /\ r' = [r EXCEPT !.stage = "verified", !.local = r.start, !.verified = TRUE]
    /\ UNCHANGED history
MatchCheckpoint ==
    /\ r.stage = "verified" /\ r.local = Cut
    /\ r' = [r EXCEPT !.stage = "trusted", !.ready = TRUE]
    /\ UNCHANGED history
PrevoteIn(domain) ==
    /\ r.stage = "trusted" /\ r.verified /\ r.ready
    /\ r.domain = domain /\ CanResumeAt(r.local, r.newFile, FALSE)
    /\ ~Quorum({Local, 2})
    /\ r' = [r EXCEPT !.stage = "prevote", !.key = TRUE,
             !.newFile = r.local + 1, !.vote = r.local + 1]
    /\ Emit(6)
Prevote == PrevoteIn(1)

\* The third member can now join. The signatures in this model are
\* precommits for the first decided block, possibly from a later round.
Collect ==
    /\ r.stage = "prevote"
    /\ \E k \in Online \ r.votes :
         /\ k = Local => r.key /\ r.vote = First
         /\ r' = [r EXCEPT !.votes = @ \cup {k}]
    /\ UNCHANGED history
Decide ==
    /\ r.stage = "prevote" /\ Quorum(r.votes)
    /\ r' = [r EXCEPT !.stage = "decided", !.local = First, !.comet = First]
    /\ UNCHANGED history
Confirm ==
    /\ r.stage = "decided" /\ Quorum(Online)
    /\ r' = [r EXCEPT !.stage = "confirmed", !.comet = r.comet + 1]
    /\ Emit(7)
TraceNext ==
    /\ UNCHANGED <<cancel, retry>>
    /\ Poll \/ Invalidate \/ Recover \/ Retire \/ RefuseOldStore \/ Install
          \/ VerifyStart \/ MatchCheckpoint \/ Prevote \/ Collect \/ Decide \/ Confirm
    /\ Exporting \/ \E log \in Logs :
         Len(history') <= Len(log) /\ history' = SubSeq(log, 1, Len(history'))

HistorySafe ==
    /\ ShutdownOrder(history,3,3,16)
    /\ r.oldKept
    /\ r.oldFatal = (r.generation = 1 /\ r.stage # "changed")
    /\ r.nonce = r.generation + (IF r.stage \in {"active","cancel"} THEN 0 ELSE cancel)
    /\ r.generation = 1 => r.start = Cut
    /\ r.stage \in {"retry","retired","installed"} => ~r.key /\ ~r.ready /\ r.comet = 0
    /\ r.stage = "installed" => r.newFile = 0 /\ r.local = 0
    /\ r.domain = 1 =>
         /\ r.generation = 1 /\ r.published = (retry = 0)
         /\ r.key => r.verified /\ r.ready /\ r.newFile = First
    /\ r.votes \subseteq Online
    /\ r.stage = "confirmed" =>
         /\ r.comet = Successor /\ r.local = First
         /\ Quorum(r.votes) /\ Local \in r.votes /\ r.vote = First
    /\ Exporting /\ r.stage # "confirmed" => ENABLED TraceNext
Report ==
    IF r.stage = "confirmed" /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
=============================================================================
