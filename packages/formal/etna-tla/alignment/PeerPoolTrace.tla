-------------------------- MODULE PeerPoolTrace --------------------------
EXTENDS ResubmitTrace
VARIABLES depth, prepared, blocks, held, tried, rejected, samples
peerVars == <<retryVars,depth,prepared,blocks,held,tried,rejected,samples>>
PeerInput == <<prefix,route,depth>>

\* Reuse the actual selection and settlement steps. A peer can import the
\* landing alone or in a batch with two empty descendants. Neither implies
\* a change of finality. Stop the original runner immediately after mining.
PeerInit ==
    /\ StartRetry /\ TwoPools /\ rounds = 0 /\ depth \in {1,3}
    /\ Exporting \/ \E log \in Logs : PeerInput = SubSeq(log[1],1,3)
    /\ prepared = 0 /\ blocks = 0 /\ held = 0
    /\ tried = {} /\ rejected = {} /\ samples = <<>>

PeerNonce == IF blocks = 0 THEN 0 ELSE nonce
PendingNonce == PeerNonce + (IF held = 0 THEN 0 ELSE 1)
RejectMask == (IF 1 \in rejected THEN 1 ELSE 0) + (IF 2 \in rejected THEN 2 ELSE 0)
PeerRead(e,tip) ==
    PeerInput \o
       <<e,blocks',held',IF blocks' = 0 THEN 0 ELSE receipt',PeerNonce',PendingNonce',
         IF blocks' = 0 THEN 0 ELSE paid',tip,RejectMask'>>
ObservePeer(e) == samples' = Append(samples, PeerRead(e,Frontier'-40))

SelectLanding ==
    /\ phase \notin {"mine","idle"} /\ RetryAction
    /\ UNCHANGED <<prepared,blocks,tried,rejected>>
    /\ IF phase' = "mine" THEN held' = peerPool' /\ ObservePeer(1)
       ELSE UNCHANGED <<held,samples>>

PrepareImport ==
    /\ prepared < depth
    /\ IF prepared = 0 THEN UNCHANGED <<prefix,rounds,route>> /\ Mine
       ELSE UNCHANGED retryVars
    /\ prepared' = prepared + 1
    /\ UNCHANGED <<blocks,held,tried,rejected,samples>>

\* Observe only after the pool has processed the new head. Both versions
\* use the parent's account nonce even when their transaction hashes differ.
ImportHead ==
    /\ UNCHANGED <<retryVars,prepared,tried,rejected>>
    /\ prepared = depth /\ blocks = 0
    /\ blocks' = prepared
    /\ held' = IF PeerNonce' > 0 THEN 0 ELSE held
    /\ ObservePeer(2)

RepeatSend ==
    /\ UNCHANGED <<retryVars,prepared,blocks>>
    /\ blocks > 0 /\ tried # {1,2}
    /\ LET v == IF 1 \in tried THEN 2 ELSE 1
       IN /\ tried' = tried \cup {v}
          /\ rejected' = IF PeerNonce > 0 THEN rejected \cup {v} ELSE rejected
          /\ held' = IF v \in rejected' THEN held ELSE v
          /\ ObservePeer(2+v)

PeerStep ==
    /\ UNCHANGED depth
    /\ SelectLanding \/ PrepareImport \/ ImportHead \/ RepeatSend

PeerNext ==
    /\ PeerStep
    /\ Exporting \/ \E log \in Logs :
          Len(samples') <= Len(log) /\ samples' = SubSeq(log,1,Len(samples'))

ExpectedPeer(e) ==
    IF e = 1 THEN PeerInput \o <<1,0,IF route = 3 THEN 1 ELSE 2,0,0,1,0,prefix,0>>
    ELSE PeerInput \o <<e,depth,0,IF route = 2 THEN 1 ELSE 2,1,1,1,4,<<0,1,3>>[e-1]>>

PeerImportOrder ==
    /\ Len(samples) <= 4
    /\ \A i \in DOMAIN samples : samples[i] = ExpectedPeer(i)
    /\ blocks > 0 => Frontier = 44 /\ inbox.records[44].parent = 40+prefix
    /\ tried = {1,2} => rejected = tried /\ Len(samples) = 4

PeerImportSpec == PeerInit /\ [][PeerNext]_peerVars /\ WF_peerVars(PeerNext)
PeerImportProgress == Order /\ [][CheckpointOrder]_vars /\ ((Exporting /\ phase = "fill") ~> (tried = {1,2}))
PeerReport ==
    IF tried = {1,2} /\ (Exporting \/ samples \in Logs)
    THEN PrintT("ETNA " \o ToString(samples)) ELSE TRUE
============================================================================
