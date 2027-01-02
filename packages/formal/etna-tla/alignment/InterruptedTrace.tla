-------------------------- MODULE InterruptedTrace --------------------------
EXTENDS CutoverTrace
VARIABLES installed, paused, replayed, owner, steps

\* Operator actions are explicit inputs. Withhold the third launch until
\* after every required restart. No corruption or faulty votes are injected.
StopAtGenesis == cancel = 0
StopAtVote == cancel = 1 \/ retry = 1

\* Twelve cutover actions include three distinct precommits. Each
\* interruption adds a stop and a restart, without advancing the head.
Bound == 12 + cancel + retry + 2 * Bit(StopAtGenesis) + 2 * Bit(StopAtVote)

InterruptedInit ==
    /\ TraceInit
    /\ installed = FALSE /\ paused = FALSE /\ replayed = FALSE /\ owner = FALSE /\ steps = 0

\* The app has published genesis, but Comet has never run on this home.
\* SIGKILL leaves c on disk and no signer history for this domain.
StopApp ==
    /\ r.stage = "verified" /\ StopAtGenesis /\ ~installed
    /\ r' = [r EXCEPT !.verified = FALSE]
    /\ installed' = TRUE /\ UNCHANGED <<paused, replayed, owner>>
    /\ Emit(8)
ReopenApp ==
    /\ r.stage = "verified" /\ installed /\ ~r.verified
    /\ r.domain = r.generation /\ r.local = r.start /\ r.newFile = 0
    /\ r' = [r EXCEPT !.verified = TRUE]
    /\ UNCHANGED <<installed, paused, replayed, owner, history>>

\* Stop both local processes at the first real prevote. The other
\* validator stays running. Its vote alone cannot advance the chain.
StopPair ==
    /\ r.stage = "prevote" /\ StopAtVote /\ ~paused
    /\ r.key /\ r.vote = First /\ r.votes = {}
    /\ r' = [r EXCEPT !.ready = FALSE, !.key = FALSE, !.verified = FALSE]
    /\ paused' = TRUE /\ UNCHANGED <<installed, replayed, owner>>
    /\ Emit(9)
ReplayPair ==
    /\ paused /\ ~replayed /\ r.stage = "prevote"
    /\ r.domain = r.generation /\ r.local = r.start
    /\ CanResumeAt(r.local, r.newFile, owner)
    /\ r' = [r EXCEPT !.verified = TRUE, !.ready = TRUE, !.key = TRUE]
    /\ replayed' = TRUE /\ UNCHANGED <<installed, paused, owner>>
    /\ Emit(10)

Continue ==
    /\ UNCHANGED <<installed, paused, replayed>>
    /\ \/ Poll \/ Invalidate \/ Recover \/ Retire \/ RefuseOldStore \/ Install
          \/ VerifyStart \/ Prevote \/ Decide \/ Confirm
       \/ /\ installed = StopAtGenesis /\ r.verified /\ MatchCheckpoint
       \/ /\ replayed = StopAtVote /\ Collect
    /\ owner' = (owner \/ (r.stage = "trusted" /\ r'.stage = "prevote" /\ r'.key))

InterruptedNext ==
    /\ UNCHANGED <<cancel, retry>>
    /\ steps' = steps + 1
    /\ StopApp \/ ReopenApp \/ StopPair \/ ReplayPair \/ Continue
    /\ Exporting \/ \E log \in Logs :
         Len(history') <= Len(log) /\ history' = SubSeq(log, 1, Len(history'))

ResumeOrder ==
    /\ HistorySafe
    /\ steps <= Bound /\ (r.stage = "confirmed") = (steps = Bound)
    /\ owner = (r.newFile = First)
    /\ installed => StopAtGenesis /\ r.domain = 1 /\ r.local >= Cut
    /\ r.stage = "verified" => ~r.ready /\ ~r.key /\ r.newFile = 0 /\ r.local = Cut
    /\ r.domain = 1 /\ r.ready => r.verified /\ installed = StopAtGenesis
    /\ paused => StopAtVote /\ r.newFile = First /\ r.vote = First
    /\ paused /\ ~replayed =>
         /\ ~r.key /\ ~r.ready /\ ~r.verified /\ r.votes = {}
         /\ r.local = Cut /\ r.comet = 0
    /\ replayed => paused /\ r.key /\ r.ready /\ r.verified
    /\ r.votes # {} => replayed = StopAtVote /\ r.key
    /\ r.stage = "confirmed" => installed = StopAtGenesis /\ replayed = StopAtVote
    /\ Exporting /\ r.stage # "confirmed" => ENABLED InterruptedNext
=============================================================================
