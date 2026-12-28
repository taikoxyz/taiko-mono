--------------------------- MODULE RetiredTrace ---------------------------
EXTENDS CutoverTrace
VARIABLES action, early, phase, home, files, samples, steps

\* The first recovery always uses nonce 0. Action 0 waits, 1 invalidates
\* nonce 1 and 2 recovers again at the same c. A separate input requests
\* one extra attempt on the retired store before the operator goes away.
RetiredInit ==
    /\ TraceInit /\ cancel = 0 /\ retry = 0
    /\ action \in 0..2 /\ early \in 0..1
    /\ Exporting => early = action % 2
    /\ phase = 0 /\ home = FALSE /\ files = {}
    /\ samples = <<>> /\ steps = 0

\* Each old CLI invocation removes the old startup publication, then
\* exits on the saved halt. Neither retry creates the replacement.
RetryOld ==
    /\ r.stage = "retired" /\ r.oldFatal
    /\ (phase = 0 /\ early = 1) \/ phase = 2
    /\ r' = [r EXCEPT !.published = FALSE]
    /\ phase' = phase + 1 /\ UNCHANGED <<home, files>>
    /\ Emit(4)

\* RECOV-8.3-3,8,9. Only a second successful recovery creates a
\* generation, though both owner actions advance the same nonce.
WhileAbsent ==
    /\ r.stage = "retired" /\ phase = early
    /\ action = 2 => RecoveryResult(Cut, Cut, r.nonce, 1, FALSE) = "recovered"
    /\ r' = CASE action = 0 -> r
              [] action = 1 -> CancelNonce(r)
              [] action = 2 -> AdvanceGeneration(r, Cut)
    /\ phase' = 2 /\ UNCHANGED <<home, files>>
    /\ Emit(11)

ExplicitInstall ==
    /\ phase = 3 /\ ~home /\ Install
    /\ home' = TRUE /\ files' = {r.generation}
    /\ UNCHANGED phase

Continue ==
    /\ UNCHANGED <<phase, home, files>>
    /\ Poll \/ Recover \/ Retire \/ VerifyStart \/ MatchCheckpoint
          \/ PrevoteIn(r.generation) \/ Collect \/ Decide \/ Confirm

\* Use the cutover observations with the two schedule inputs of this
\* experiment and three additional file-system observations on node 0.
RetiredNext ==
    /\ UNCHANGED <<cancel, retry, action, early>>
    /\ steps' = steps + 1
    /\ RetryOld \/ WhileAbsent \/ ExplicitInstall \/ Continue
    /\ IF history' = history THEN UNCHANGED samples
       ELSE samples' = Append(samples, <<action, early>> \o
                SubSeq(history'[Len(history')], 3, 19) \o
                <<Bit(home'), Bit(1 \in files'), Bit(2 \in files')>>)
    /\ Exporting \/ \E log \in Logs :
         Len(samples') <= Len(log) /\ samples' = SubSeq(log, 1, Len(samples'))

RetiredOrder ==
    /\ ShutdownOrder(samples,3,3,16)
    /\ steps <= 14 + early /\ (r.stage = "confirmed") = (steps = 14 + early)
    /\ r.oldKept /\ r.oldFatal = (r.generation > 0 /\ r.stage # "changed")
    /\ r.generation = IF phase >= 2 /\ action = 2 THEN 2 ELSE Bit(steps >= 2)
    /\ r.nonce = IF phase >= 2 /\ action > 0 THEN 2 ELSE Bit(steps >= 2)
    /\ r.generation > 0 => r.start = Cut
    /\ r.published = (phase = 0 \/ (phase = 2 /\ early = 0))
    /\ r.stage = "retired" =>
         /\ r.domain = 0 /\ r.local = OldTip /\ r.comet = 0
         /\ ~r.ready /\ ~r.key /\ r.vote = 0 /\ r.newFile = 0
    /\ home = (r.domain > 0)
    /\ files = IF home THEN {r.generation} ELSE {}
    /\ home => phase = 3 /\ r.domain = r.generation
    /\ r.domain > 0 /\ r.key => r.ready /\ r.verified /\ r.newFile = First
    /\ r.stage = "confirmed" =>
         /\ home /\ r.local = First /\ r.comet = Successor /\ r.vote = First
         /\ Quorum(r.votes) /\ Local \in r.votes /\ r.votes \subseteq Online
    /\ Exporting /\ r.stage # "confirmed" => ENABLED RetiredNext

RetiredReport ==
    IF r.stage = "confirmed" /\ (Exporting \/ samples \in Logs)
    THEN PrintT("ETNA " \o ToString(samples))
    ELSE TRUE
===========================================================================
