-------------------------- MODULE SignerAdmission --------------------------
EXTENDS Naturals, FiniteSets, Sequences
CONSTANT Fault
\* SPEC: CONS-3.1-4/5; RECOV-8.2-1/2/3/4/5/6; RECOV-8.4-2/7/14a;
\* SYNC-9-4/5/6a/10/11/13/14.
\* EXTERNAL certificates: authenticated process/store binding, verified WAL
\* predecessor/prefix and replay retry, verified committed chain, own-finalized
\* recovery/origin/genesis and exact checkpoint comparison. These certificates
\* are assumptions, NOT a model or verification of stock WAL replay or crypto.
\* GrantTrustCertificate is a NEW per-session own-finalized target read and
\* matching certificate; it never reads networkC. At the authenticated origin
\* EL/genesis certificates suffice; later targets also need slot-285 data.
\* Bounds: two generations, heights 1..2, two representative ordered HRS
\* markers per height, two
\* fresh signatures, two sessions, one pending checkpoint. Full domains include
\* deployment identity; another deployment's requests cannot use these records.
\* General proposal/round/step replay semantics are excluded.
Domains == {<<"deployment0",0>>, <<"deployment0",1>>}
Domain(g) == <<"deployment0",g>>
Ranks == {1,2,7,8}
Height(rank) == ((rank-1) \div 6) + 1
Max(a,b) == IF a >= b THEN a ELSE b
Blank == [rank |-> 0, bytes |-> "none", floor |-> 1, binding |-> "store0"]
VARIABLE s
vars == <<s>>
AdmissionKnowledge(g) == IF Fault = "shared-generation" THEN g = s.networkG
  ELSE g = s.ownG /\ s.originOK[g] /\ s.genesisOK[g]
Init == s = [durable |-> [d \in Domains |-> Blank], required |-> [d \in Domains |-> 1],
  ledger |-> {}, signed |-> 0, unknown |-> FALSE, connected |-> FALSE, sessions |-> 0,
  g |-> 0, ownG |-> 0, networkG |-> 0, networkC |-> 0, originC |-> 0, ownC |-> 0,
  originOK |-> [g \in 0..1 |-> g = 0], genesisOK |-> [g \in 0..1 |-> g = 0],
  boundary |-> 0, target |-> 0, dataReady |-> FALSE, trust |-> "untrusted",
  entryRank |-> 0, entryDomain |-> Domain(0), liveHeight |-> 0, trustedSession |-> 0,
  unusedProgress |-> FALSE, replay |-> "closed", lostReply |-> FALSE, resumed |-> FALSE, recoveredSign |-> FALSE,
  signAudit |-> [trusted |-> TRUE, eligible |-> TRUE, own |-> TRUE]]
\* Chain progress and the node's own finalized observations are independent.
PublishCheckpoint == /\ s.networkC = 0 /\ s' = [s EXCEPT !.networkC = 1]
L1Recover == /\ s.networkG = 0 /\ s' = [s EXCEPT !.networkG = 1, !.originC = s.networkC]
ObserveGeneration == /\ s.ownG < s.networkG
  /\ s' = [s EXCEPT !.ownG = s.networkG, !.ownC = Max(@,s.originC),
       !.target = Max(@,s.originC), !.trust = "untrusted", !.trustedSession = 0,
       !.liveHeight = 0, !.replay = "closed"]
FetchOriginCertificate == /\ s.ownG = 1 /\ ~s.originOK[1]
  /\ s' = [s EXCEPT !.originOK[1] = TRUE]
CheckGenesisCertificate == /\ s.originOK[1] /\ ~s.genesisOK[1]
  /\ s' = [s EXCEPT !.genesisOK[1] = TRUE]
ObserveCheckpoint == /\ s.networkC > s.ownC
  /\ s' = [s EXCEPT !.ownC = s.networkC, !.target = s.networkC, !.trust = "pending", !.trustedSession = 0]
FetchCheckpointData == /\ ~s.dataReady /\ s' = [s EXCEPT !.dataReady = TRUE]
CatchUpCertificate == /\ s.dataReady /\ s.boundary < s.target
  /\ s' = [s EXCEPT !.boundary = s.target]

\* Cert is an externally checked admission result. It is never inferred from
\* a log line, copied instance ID, common/global L1 knowledge, or an EL snapshot.
Connect(g, cert) ==
  /\ ~s.connected /\ s.sessions < 2 /\ ~s.unknown /\ g \in 0..1
  /\ LET d == Domain(g)
         old == s.durable[d]
         used == old.rank > 0
         need == IF used /\ cert \in {"lost","committed"}
                 THEN Max(old.floor, Height(old.rank)+1) ELSE old.floor
         stored == IF Fault = "continuity-floor" THEN old.floor ELSE need
         boundary == IF g # s.g THEN s.originC
                     ELSE IF cert = "committed" THEN Height(old.rank) ELSE s.boundary
     IN /\ AdmissionKnowledge(g)
        /\ cert \in (IF used THEN {"replay","lost","committed"} ELSE {"fresh"})
        /\ s' = [s EXCEPT !.connected = TRUE, !.sessions = @ + 1, !.g = g,
             !.durable[d] = [old EXCEPT !.floor = stored,
                   !.binding = IF cert = "lost" THEN "store1" ELSE @],
             !.required[d] = Max(@,need),
             !.boundary = boundary, !.entryRank = old.rank, !.entryDomain = d,
             !.liveHeight = IF used THEN 0 ELSE boundary+1, !.trustedSession = 0,
             !.replay = IF cert = "replay" THEN "unconfirmed" ELSE "closed",
             !.trust = "untrusted"]
GrantTrustCertificate ==
  /\ s.connected /\ AdmissionKnowledge(s.g)
  /\ s.boundary >= s.target
  /\ (s.target = (IF s.g = 0 THEN 0 ELSE s.originC) \/ s.dataReady)
  /\ s' = [s EXCEPT !.trust = "trusted", !.trustedSession = s.sessions]
\* Disconnect invalidates the replay attempt even if the same process reconnects.
Disconnect == /\ s.connected
  /\ s' = [s EXCEPT !.connected = FALSE, !.trust = "untrusted", !.trustedSession = 0,
       !.liveHeight = 0, !.replay = "closed",
       !.durable = IF Fault = "restart-reset"
                   THEN [s.durable EXCEPT ![Domain(s.g)] = Blank] ELSE @]
LoseSignerState == /\ ~s.unknown /\ s' = [s EXCEPT !.unknown = TRUE, !.trust = "untrusted"]
\* An authenticated equal-HRS/sign-byte retry confirms the saved decision in
\* this verified replay attempt; no reader-offset test is claimed here.
ConfirmReplayCertificate ==
  /\ s.connected /\ s.trust = "trusted" /\ s.g = s.ownG /\ s.replay = "unconfirmed"
  /\ s.durable[Domain(s.g)].rank > 0 /\ ~s.unknown
  /\ s' = [s EXCEPT !.replay = "confirmed"]
CommitCertificate ==
  /\ s.connected /\ s.durable[Domain(s.g)].rank > 0
  /\ s.boundary < Height(s.durable[Domain(s.g)].rank)
  /\ s' = [s EXCEPT !.boundary = Height(s.durable[Domain(s.g)].rank), !.replay = "closed"]
Sign(d, rank, bytes, loseReply) ==
  /\ s.connected /\ ~s.unknown /\ d = Domain(s.g) /\ AdmissionKnowledge(s.g)
  /\ rank \in Ranks /\ bytes \in {"block0","block1"} /\ loseReply \in BOOLEAN
  /\ ((s.trust = "trusted" /\ s.trustedSession = s.sessions) \/
       (Fault = "pending-target" /\ s.trust = "pending"))
  /\ LET old == s.durable[d]
         retry == rank = old.rank /\ bytes = old.bytes
         fresh == rank > old.rank /\ s.signed < 2
         continued == old.rank = 0 \/ Height(rank) > Height(old.rank) \/
                      s.replay = "confirmed" \/ s.liveHeight = Height(rank)
     IN /\ Height(rank) = s.boundary + 1 /\ Height(rank) >= old.floor
        /\ retry \/ (fresh /\ continued)
        /\ s' = [s EXCEPT !.durable[d] = [old EXCEPT !.rank = rank, !.bytes = bytes],
             !.ledger = @ \cup {<<d,rank,bytes>>}, !.signed = IF fresh THEN @ + 1 ELSE @,
             !.liveHeight = IF fresh THEN Height(rank) ELSE @,
             !.unusedProgress = @ \/ (fresh /\ s.sessions = 2 /\ s.entryRank = 0 /\
                 s.entryDomain = d /\ old.rank = 1 /\ rank = 2),
             !.lostReply = @ \/ loseReply,
             !.resumed = @ \/ (fresh /\ s.sessions = 2 /\ s.replay = "confirmed" /\ s.lostReply),
             !.recoveredSign = @ \/ (fresh /\ s.g = 1),
             !.signAudit = [trusted |-> s.trust = "trusted" /\ s.trustedSession = s.sessions,
                 eligible |-> Height(rank) = s.boundary+1 /\ Height(rank) >= old.floor,
                 own |-> s.g = s.ownG /\ s.originOK[s.g] /\ s.genesisOK[s.g] /\
                   (s.g = 0 \/ (s.ownC >= s.originC /\ s.target >= s.originC))]]
Next == PublishCheckpoint \/ L1Recover \/ ObserveGeneration \/ FetchOriginCertificate
     \/ CheckGenesisCertificate \/ ObserveCheckpoint \/ FetchCheckpointData \/ CatchUpCertificate
     \/ (\E g \in 0..1, c \in {"fresh","replay","lost","committed"} : Connect(g,c))
     \/ GrantTrustCertificate \/ Disconnect \/ LoseSignerState \/ ConfirmReplayCertificate \/ CommitCertificate
     \/ (\E d \in Domains \cup {<<"other-deployment",0>>}, r \in Ranks,
            b \in {"block0","block1"}, lost \in BOOLEAN : Sign(d,r,b,lost))
Spec == Init /\ [][Next]_vars
NoDoubleSign == \A a,b \in s.ledger : a[1] = b[1] /\ a[2] = b[2] => a[3] = b[3]
DurableContinuityFloor == \A d \in Domains : s.durable[d].floor >= s.required[d]
PendingTargetFences == s.signAudit.trusted
OwnGenerationAuthentication == s.signAudit.own
EligibleHeight == s.signAudit.eligible
OwnOriginMinimum == s.ownG = 0 \/ (s.ownC >= s.originC /\ s.target >= s.originC)
Safety == OwnOriginMinimum /\ NoDoubleSign /\ DurableContinuityFloor /\ PendingTargetFences /\ OwnGenerationAuthentication /\ EligibleHeight
DenyUnusedSessionProgress == ~s.unusedProgress
DenyLostReplyReplay == ~s.resumed
DenyOwnAuthenticatedGeneration == ~s.recoveredSign
=============================================================================
