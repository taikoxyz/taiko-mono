-------------------------- MODULE LandingRecovery --------------------------
EXTENDS Naturals, Sequences, FiniteSets
CONSTANT Fault
\* SPEC: LAND-6.1-1..8 and its land pseudocode; PROOF-6.2-8/9/10/15/35;
\* RECOV-8-47/48, RECOV-8.3-3/7/8/9/14/16, RECOV-8.4-3/4.
\* Authenticated proofs, retained origins, identities and DAO authority are
\* assumed inputs. This is not proof verification, hashing or contract execution.
\* Bounds: heights 0..3, two Comet branches with identical EL hashes, one job,
\* one competing landing, one recovery, reissued authorization, nonce 0..2, time 0..2, two rule args.
\* FI cursor=i is a representative one-entry-per-block path, not all FI paths.
Identity(g, i, branch) == [el |-> i + 10, comet |-> <<g, branch, i>>, head |-> i]
Origin(g, c) == [generation |-> g, height |-> c, fallback |-> "fixed-keys", params |-> "fixed-params"]
Job(g, p, h, origin, base, branch) ==
  [g |-> g, p |-> p, h |-> h, origin |-> origin,
   cuts |-> [i \in p..h |-> IF i = p THEN base ELSE Identity(g, i, branch)],
   blobs |-> [j \in 1..(h-p) |-> <<g, p+j, branch>>]]
Protocol(g,c,head,current,origin,nonce) ==
  [g |-> g, c |-> c, head |-> head, current |-> current, origin |-> origin, nonce |-> nonce]
VARIABLE s
vars == <<s>>
Init == s = [g |-> 0, c |-> 0, head |-> 0, current |-> Identity(0,0,"red"),
  origin |-> Origin(0,0), nonce |-> 0, time |-> 0,
  authReady |-> FALSE, auth |-> [g |-> 0, c |-> 0, nonce |-> 0, deadline |-> 0, args |-> "rules0"],
  receipt |-> {}, recordParent |-> 0, jobReady |-> FALSE,
  job |-> Job(0,0,1,Origin(0,0),Identity(0,0,"red"),"red"),
  captured |-> Job(0,0,1,Origin(0,0),Identity(0,0,"red"),"red"), submitted |-> FALSE, competed |-> FALSE,
  overlap |-> FALSE, rejectedStale |-> FALSE, recovered |-> FALSE,
  landingAudit |-> [ok |-> TRUE, accepted |-> FALSE, beforeC |-> 0, afterC |-> 0,
    lastH |-> 0, executed |-> {}, parent |-> 0, beforeHead |-> 0, afterHead |-> 0,
    current |-> Identity(0,0,"red"), terminal |-> Identity(0,0,"red")],
  recoveryAudit |-> [ok |-> TRUE, beforeC |-> 0, afterC |-> 0,
                     beforeHead |-> 0, afterHead |-> 0, originC |-> 0, accepted |-> FALSE,
    before |-> Protocol(0,0,0,Identity(0,0,"red"),Origin(0,0),0),
    after |-> Protocol(0,0,0,Identity(0,0,"red"),Origin(0,0),0)]]
Capture(h, branch) ==
  /\ ~s.jobReady /\ h \in (s.c+1)..3 /\ branch \in {"red", "blue"}
  /\ s.c = s.origin.height \/ branch = s.current.comet[2]
  /\ LET j == Job(s.g, s.c, h, s.origin, s.current, branch)
     IN s' = [s EXCEPT !.job = j, !.captured = j, !.jobReady = TRUE]
\* A different sound job may land after capture, including strictly inside it.
Compete(k, branch) ==
  /\ ~s.competed /\ k \in (s.c+1)..3 /\ branch \in {"red","blue"}
  /\ s.c = s.origin.height \/ branch = s.current.comet[2]
  /\ s' = [s EXCEPT !.c = k, !.head = k, !.current = Identity(s.g,k,branch), !.competed = TRUE]
Submit ==
  /\ s.jobReady /\ ~s.submitted
  /\ LET j == s.job
         rangeOK == j.g = s.g /\ j.origin = s.origin /\ j.p <= s.c /\ s.c < j.h
         fullMatch == IF rangeOK THEN j.cuts[s.c] = s.current ELSE FALSE
         elMatch == IF rangeOK THEN j.cuts[s.c].el = s.current.el ELSE FALSE
         accepted == rangeOK /\ (IF Fault = "el-only-cut" THEN elMatch ELSE fullMatch)
         rewritten == IF Fault = "rebase-job" /\ accepted /\ j.p < s.c
                      THEN [j EXCEPT !.p = s.c,
                           !.blobs = SubSeq(j.blobs, s.c-j.p+1, Len(j.blobs))] ELSE j
         post == [s EXCEPT !.submitted = TRUE, !.job = rewritten,
          !.c = IF accepted THEN j.h ELSE @, !.head = IF accepted THEN j.cuts[j.h].head ELSE @,
          !.current = IF accepted THEN j.cuts[j.h] ELSE @,
          !.recordParent = IF accepted THEN s.c ELSE @,
          !.receipt = IF accepted THEN (s.c+1)..j.h ELSE {},
          !.overlap = @ \/ (accepted /\ j.p < s.c /\ s.c < j.h)]
     IN s' = [post EXCEPT !.landingAudit = [ok |-> ~accepted \/ fullMatch,
          accepted |-> accepted, beforeC |-> s.c, afterC |-> post.c, lastH |-> j.h,
          executed |-> post.receipt, parent |-> post.recordParent,
          beforeHead |-> s.head, afterHead |-> post.head,
          current |-> post.current, terminal |-> j.cuts[j.h]]]
\* Authorization is an external immutable envelope, not an Inbox queue/lock.
Authorize(deadline, args) ==
  /\ deadline \in 0..2 /\ args \in {"rules0","rules1"}
  /\ s' = [s EXCEPT !.authReady = TRUE, !.auth = [g |-> s.g, c |-> s.c, nonce |-> s.nonce,
                              deadline |-> deadline, args |-> args]]
Invalidate == /\ s.nonce < 2 /\ s' = [s EXCEPT !.nonce = @ + 1]
Tick == /\ s.time < 2 /\ s' = [s EXCEPT !.time = @ + 1]
Recover(args) ==
  /\ s.authReady /\ s.g = 0 /\ s.nonce < 2 /\ args \in {"rules0","rules1"}
  /\ LET a == s.auth
         fresh == a.g = s.g /\ a.c = s.c /\ a.nonce = s.nonce /\
                   s.time <= a.deadline /\ args = a.args
         accepted == a.g = s.g /\ a.nonce = s.nonce /\ s.time <= a.deadline /\
                   args = a.args /\ (Fault = "stale-recovery" \/ a.c = s.c)
         post == [s EXCEPT !.g = IF accepted THEN @ + 1 ELSE @,
          !.nonce = IF accepted THEN @ + 1 ELSE @,
          !.origin = IF accepted THEN Origin(s.g+1,s.c) ELSE @,
          !.recovered = @ \/ accepted, !.rejectedStale = @ \/ (~accepted /\ a.c # s.c)]
     IN s' = [post EXCEPT !.recoveryAudit = [ok |-> ~accepted \/ fresh,
          beforeC |-> s.c, afterC |-> post.c, beforeHead |-> s.head,
          afterHead |-> post.head, originC |-> IF accepted THEN post.origin.height ELSE post.c,
          accepted |-> accepted, before |-> Protocol(s.g,s.c,s.head,s.current,s.origin,s.nonce),
          after |-> Protocol(post.g,post.c,post.head,post.current,post.origin,post.nonce)]]
Next == (\E h \in 1..3, b \in {"red","blue"} : Capture(h,b) \/ Compete(h,b))
     \/ Submit \/ (\E d \in 0..2, a \in {"rules0","rules1"} : Authorize(d,a))
     \/ Invalidate \/ Tick \/ (\E a \in {"rules0","rules1"} : Recover(a))
Spec == Init /\ [][Next]_vars
FullCutIdentity == s.landingAudit.ok
ImmutableJob == s.job = s.captured
SuffixOnly == LET a == s.landingAudit IN ~a.accepted \/
  (a.executed = (a.beforeC+1)..a.afterC /\ a.afterC = a.lastH /\ a.parent = a.beforeC /\
   a.beforeHead <= a.afterHead /\ a.afterHead-a.beforeHead <= a.afterC-a.beforeC /\
   a.current = a.terminal /\ a.afterHead = a.terminal.head)
RecoveryExecutionTime == s.recoveryAudit.ok
RecoveryPreservesCheckpoint == /\ s.recoveryAudit.beforeC = s.recoveryAudit.afterC
  /\ s.recoveryAudit.beforeHead = s.recoveryAudit.afterHead
  /\ s.recoveryAudit.originC = s.recoveryAudit.afterC
RecoveryAtomicity == LET a == s.recoveryAudit IN
  IF a.accepted THEN /\ a.after.g = a.before.g + 1 /\ a.after.nonce = a.before.nonce + 1
     /\ a.after.c = a.before.c /\ a.after.head = a.before.head /\ a.after.current = a.before.current
     /\ a.after.origin = Origin(a.after.g,a.after.c)
  ELSE a.after = a.before
Safety == RecoveryAtomicity /\ FullCutIdentity /\ ImmutableJob /\ SuffixOnly /\ RecoveryExecutionTime /\ RecoveryPreservesCheckpoint
DenyOverlapLanding == ~s.overlap
DenyStaleRejectionAndRecovery == ~(s.rejectedStale /\ s.recovered)
=============================================================================
